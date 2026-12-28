import Grain
import SwiftUI
import UniformTypeIdentifiers

/// Photos in a folder are added where they are. Every card or stick starts on Copy, since it leaves the
/// Mac again. Someone who asks for copies of a folder keeps that choice while the window is open.
struct ImportMode: Equatable {
    private(set) var copy = false
    private var leaves = false, asked = false

    /// Added from a medium that goes away and takes the files with it.
    var staysOnCard: Bool { leaves && !copy }

    mutating func choose(copy: Bool) {
        if !leaves { asked = copy }
        self.copy = copy
    }

    /// A review of tracked folders starts afresh, but by the same rule.
    mutating func open(removable: Bool, review: Bool = false) {
        if review { asked = false }
        leaves = removable
        copy = removable || asked
    }
}

struct ImportWorkspace: View {
    /// The cards that hold these folders. The checks have none to put in.
    static var cards = CardImport.sources
    let lib: Library
    let projects: Projects
    @ViewState private var selection = ImportSelection()
    @ViewState private var source = URL.picturesDirectory
    /// The folder picked in this window, whoever took the photos.
    @ViewState private var picked: URL?
    @ViewState private var destinations = [String: CardImport.Destination]()
    @ViewState private var checked: (saved: CardImport.Destination, available: Bool)?
    @FocusState private var enteringCredit: Bool
    @FocusState private var choosingCredit: Bool
    @FocusState private var onPhotos: Bool
    @ViewState private var people = [String]()
    @ViewState private var regular: String?
    @ViewState private var addingPerson = false
    @ViewState private var overPeople = false
    @ViewState private var changing = false
    @ViewState private var second: URL?
    @ViewState private var free: Int64?
    @ViewState private var shortage: String?
    @ViewState private var importing = ImportMode()
    @ViewState private var name = ""
    @ViewState private var subfolderChoice: Bool?
    @ViewState private var message: String?
    @ViewState private var dropping = false
    @ViewState private var reviewing = false
    @ViewState private var trackable: URL?
    @ViewState private var track = false
    @ViewState private var probing: Task<Void, Never>?
    @ViewState private var checking = false
    @ViewState private var roots = [URL]()

    private var copy: Bool { importing.copy }

    private var credit: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var saved: CardImport.Destination? {
        guard copy, picked == nil else { return nil }
        return destinations[credit] ?? destinations[""]
    }
    /// Nothing until the saved folder has been found.
    private var available: Bool? { checked?.saved == saved ? checked?.available : nil }
    private var destination: URL? { picked ?? (available == true ? saved?.folder : nil) }
    private var byPhotographer: Bool {
        !credit.isEmpty && (subfolderChoice ?? destinations[credit]?.subfolder ?? true)
    }

    private var photographer: some View {
        HStack(spacing: 4) {
            SectionTitle("Photographer")
            TextField("From the photo", text: $name)
                .textFieldStyle(.plain).focused($enteringCredit).accessibilityLabel("Photographer")
        }
        .padding(.horizontal, 7).frame(height: 24).chip(.well)
        .focusRing(enteringCredit)
    }

    private func photographers(rows: Int) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            SectionTitle("Photographer").accessibilityAddTraits(.isHeader)
            PhotographerList(name: $name, adding: $addingPerson, people: people, regular: regular, rows: rows,
                             focused: $choosingCredit, typing: $enteringCredit)
                .onHover { overPeople = $0 }
        }
    }

    private func listPeople() { people = PhotographerList.people(lib.photos, known: lib.credits + destinations.keys) }

    /// Nobody's place in the list changes under the pointer or once someone has been chosen.
    private func findRegular() async {
        regular = nil
        guard !people.isEmpty, !selection.scanning, !selection.files.isEmpty else { return }
        let found = await CardImport.regular(selection.files, in: lib.photos)
        guard !Task.isCancelled, let found, let place = people.firstIndex(of: found) else { return }
        regular = found
        if name.isEmpty, !addingPerson, !overPeople { people.insert(people.remove(at: place), at: 0) }
    }

    /// Without a name the photos go straight into the chosen folder.
    private var subfolder: String? {
        byPhotographer ? credit : nil
    }

    private var target: URL? {
        guard copy, let destination else { return nil }
        return try? CardImport.destination(in: destination, photographer: subfolder)
    }

    /// What the lit choice does, beside it.
    private var meaning: String {
        if importing.staysOnCard { return "Your photos stay on this card. flowstate can’t open them once it’s removed or erased." }
        return copy ? "Copies and checks each file. Identical files are skipped." : "Leaves your files where they are."
    }

    private var summary: String {
        guard let target else { return "Choose a destination folder" }
        return "To " + target.folderLabel + "\n" + capacity
    }

    private var capacity: String {
        var parts = [photoCountLabel(selection.selectedCount)]
        if let bytes = selection.selectedBytes { parts.append(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)) }
        if let free { parts.append(ByteCountFormatter.string(fromByteCount: free, countStyle: .file) + " free") }
        return parts.joined(separator: ", ")
    }

    @concurrent private static func freeSpace(_ folder: URL) async -> Int64? { CardImport.freeSpace(folder) }

    /// What decides whether the copies fit.
    private struct Room: Equatable {
        let listing: ObjectIdentifier, count: Int, bytes: Int64?, folders: [URL], subfolder: String?
    }
    private struct Listed: Equatable { let listing: ObjectIdentifier, scanning: Bool }

    private var room: Room {
        Room(listing: selection.listing, count: selection.selectedCount, bytes: selection.selectedBytes,
             folders: [destination, second].compactMap { $0 }, subfolder: subfolder)
    }

    private func choices(_ height: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 0) {
                mode("Add", enabled: false)
                mode("Copy", enabled: true)
            }
            Text(meaning).foregroundStyle(importing.staysOnCard ? Color.ink : .quietInk)
                .fixedSize(horizontal: false, vertical: true)
            Hairline()
            Group {
                if people.isEmpty { photographer } else { photographers(rows: height < 640 ? 2 : 6) }
            }
            .id(copy)
        }
        .padding(Style.edge)
    }

    private var copyPanel: some View {
        VStack(alignment: .leading, spacing: 0) {
            Hairline()
            SectionTitle("Destination").accessibilityAddTraits(.isHeader).padding(.horizontal, Style.edge).frame(height: 30)
            HStack {
                Label(destination?.folderLabel ?? "Choose a folder", systemImage: "folder")
                    .lineLimit(1).truncationMode(.middle).help(destination?.path ?? "Choose a folder")
                Spacer(minLength: 0)
                Button(changing ? "Done" : "Change…") { changing.toggle() }
                    .accessibilityLabel(changing ? "Close destination folders" : "Change destination")
            }.padding(.horizontal, Style.edge)
            if changing {
                ImportBrowser(folder: Binding(get: { destination ?? .picturesDirectory }, set: { picked = $0 }),
                              title: "Folders", importing: true, selected: destination != nil)
                    .frame(height: 212)
            }
            Toggle("Create photographer subfolder", isOn: Binding(
                get: { byPhotographer }, set: { subfolderChoice = $0 }
            )).disabled(credit.isEmpty).padding(.horizontal, Style.edge).padding(.top, 10)
            HStack {
                Button("Second copy…") { chooseDestination($second) }
                    .help("Make another checked copy on a different drive")
                if let second {
                    Text(second.folderLabel).font(.fileName(Style.small)).lineLimit(1).truncationMode(.head).help(second.path)
                    Button { self.second = nil } label: { Image(systemName: "xmark") }
                        .help("Remove second copy").accessibilityLabel("Remove second copy")
                }
            }.padding(.horizontal, Style.edge).frame(height: 40)
        }
        .background(Color.panel)
        .task(id: destination) {
            free = nil
            guard let destination else { return }
            let bytes = await Self.freeSpace(destination)
            if !Task.isCancelled { free = bytes }
        }
        .task(id: room) {
            shortage = nil
            let files = selection.selectedFiles
            // Only the second drive gets photos that the project already has.
            let first = second == nil ? files : files.filter { selection.known[$0] == nil }
            for folder in room.folders where shortage == nil {
                let found = await CardImport.shortage(folder == destination ? first : files, in: folder, photographer: subfolder)
                guard !Task.isCancelled else { return }
                shortage = found
            }
        }
    }

    /// What is still in the way of the import.
    private var obstacle: String? {
        if let message { return message }
        if copy, let shortage { return shortage }
        if available == false { return "Saved folder unavailable. Choose a destination." }
        return copy && destination != nil && target == nil ? "Enter a valid photographer folder name" : nil
    }

    private func empty(_ height: CGFloat) -> some View {
        ScrollView {
            VStack(spacing: 12) {
                Image(systemName: "folder.badge.plus").font(.system(size: 30)).foregroundStyle(Color.quietInk)
                Text("Drop photos or a folder here").font(.system(size: Style.title, weight: .medium))
                Text("Insert a card or choose a source on the left.").foregroundStyle(Color.quietInk)
                Button("Choose files or folders…", action: chooseFiles)
                if !lib.trackedFolders.isEmpty {
                    SectionTitle("Tracked folders").frame(maxWidth: .infinity, alignment: .leading).padding(.top)
                    ForEach(lib.trackedFolders, id: \.self) { folder in
                        Hairline()
                        HStack {
                            Button(folder.lastPathComponent) { select([folder]) }.help(folder.path)
                            Spacer()
                            if lib.offlineFolders.contains(folder) { Text("Offline") }
                            else if lib.scanningFolders { Text("Checking…") }
                            else {
                                let files = lib.newPhotos.filter { $0.pathComponents.starts(with: folder.pathComponents) }
                                if files.isEmpty { Text("Up to date") }
                                else { Button(photoCountLabel(files.count, verb: "Review")) { select(files, review: true) } }
                            }
                        }
                    }
                }
            }.frame(maxWidth: 510).padding(24).frame(maxWidth: .infinity, minHeight: height)
        }
        .scrollBounceBehavior(.basedOnSize)
    }

    private func settings(_ height: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    choices(height)
                    if copy { copyPanel }
                    else {
                        if let trackable {
                            if lib.trackingIncludes(trackable) {
                                Label("Tracked", systemImage: "checkmark").foregroundStyle(Color.quietInk).padding(Style.edge)
                            } else {
                                VStack(alignment: .leading, spacing: 6) {
                                    Toggle("Track this folder", isOn: $track)
                                    Text("New photos wait for your review").foregroundStyle(Color.quietInk)
                                }.padding(Style.edge)
                            }
                        }
                    }
                }
            }.scrollBounceBehavior(.basedOnSize)
            if copy {
                Hairline()
                Text(summary).font(.figures(Style.body)).lineSpacing(4)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, Style.edge).padding(.top, 8)
                    .help([target?.path, summary].compactMap { $0 }.joined(separator: "\n"))
                    .task(id: selection.files.count) { await selection.measure() }
                    .id(selection.listing)
            }
            if let obstacle {
                Text(obstacle).lineLimit(2).truncationMode(.middle).help(obstacle)
                    .foregroundStyle(message == nil && (shortage == nil || !copy) ? Color.quietInk : Color.warning)
                    .padding(.horizontal, Style.edge)
            }
            Button(action: submit) {
                Text(photoCountLabel(selection.selectedCount, verb: "Import")).frame(maxWidth: .infinity)
            }
            .buttonStyle(StudioButtonStyle(primary: true))
            .disabled(lib.job != nil || selection.scanning || selection.selectedCount == 0 || (copy && (target == nil || shortage != nil)))
            .padding(Style.edge)
        }.background(Color.panel)
    }

    var body: some View {
        GeometryReader { area in
            HStack(spacing: 1) {
                VStack(spacing: 0) {
                    ImportBrowser(folder: Binding(get: { source }, set: { select([$0]) }), title: "Source",
                                  importing: true, selected: !reviewing && !roots.isEmpty, other: chooseFiles, foundCard: useCard,
                                  recent: lib.recentSources, sources: lib.importCards)
                    Button("Lightroom catalogue…") { projects.chooseClassic() }
                        .buttonStyle(PanelActionStyle()).padding(.horizontal, Style.edge).padding(.bottom, Style.edge)
                        .accessibilityLabel("Import Lightroom Catalogue…")
                }
                .frame(width: min(220, max(176, area.size.width * 0.16))).background(Color.panel)
                if roots.isEmpty && message == nil {
                    empty(area.size.height)
                } else {
                    ImportGrid(selection: selection, checking: checking)
                        .background {
                            Color.clear.focusable().focusEffectDisabled().focused($onPhotos)
                                .takesKeys(lib.keyboard) { if lib.sheet == .ingest { onPhotos = true } }
                                .onKeyPress(keys: [.tab]) { press in
                                    guard press.modifiers.isEmpty, !lib.keyboard.reachesAll() else { return .ignored }
                                    if people.isEmpty { enteringCredit = true } else { choosingCredit = true }
                                    return .handled
                                }
                        }
                    settings(area.size.height).frame(width: min(310, max(260, area.size.width * 0.24)))
                }
            }
        }
        .foregroundStyle(Color.ink).background(Color.well)
        .overlay {
            if dropping { Rectangle().strokeBorder(Color.active, lineWidth: 2).allowsHitTesting(false) }
        }
        .dropDestination(for: URL.self) { urls, _ in
            guard lib.sheet == .ingest, !urls.isEmpty, urls.allSatisfy(\.isFileURL) else { return false }
            select(urls)
            return true
        } isTargeted: { dropping = $0 }
        .buttonStyle(StudioButtonStyle())
        .toggleStyle(StudioToggleStyle()).font(.system(size: 12))
        .onAppear {
            destinations = (try? lib.catalogue.importDestinations()) ?? [:]
            listPeople()
            if !lib.reviewAdditions.isEmpty {
                select(lib.reviewAdditions, review: true)
                return
            }
            if let card = lib.offeredCard { useCard(card) }
            else if !lib.droppedFiles.isEmpty {
                select(lib.droppedFiles)
                lib.droppedFiles = []
            }
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didUnmountNotification)) { event in
            guard let volume = event.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL,
                  roots.contains(where: { $0.pathComponents.starts(with: volume.pathComponents) }) else { return }
            probing?.cancel()
            checking = false
            selection.reset()
            lib.importCards = []
            trackable = nil
            reviewing = false
            roots = []
            message = "Drive disconnected. Choose another source."
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didMountNotification)) { event in
            guard reviewing, let volume = event.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL,
                  roots.contains(where: { $0.pathComponents.starts(with: volume.pathComponents) }) else { return }
            lib.discardImport()
        }
        .onChange(of: lib.sheet) {
            if lib.sheet != .ingest { enteringCredit = false; choosingCredit = false; onPhotos = false }
        }
        .onChange(of: copy && second != nil, initial: true) { selection.secondCopy = copy && second != nil }
        .onDisappear { probing?.cancel(); selection.cancel() }
        .task(id: Listed(listing: selection.listing, scanning: selection.scanning)) { await findRegular() }
        .task(id: saved) {
            guard let saved else { return }
            let available = await saved.available()
            if !Task.isCancelled { checked = (saved, available) }
        }
    }

    private func mode(_ title: String, enabled: Bool) -> some View {
        Button(title) { importing.choose(copy: enabled); track = false; message = nil }
            .buttonStyle(ToolButtonStyle(active: copy == enabled, word: true, width: 48)).font(.system(size: Style.heading, weight: .medium))
            .help(enabled ? "Copy the photos into a folder and check each copy" : "Use the files where they are, without a second file")
    }

    private func useCard(_ card: URL) {
        guard roots.isEmpty, !reviewing, lib.sheet == .ingest else { return }
        select([card.appending(component: "DCIM", directoryHint: .isDirectory)])
    }

    private func select(_ roots: [URL], review: Bool = false) {
        guard let first = roots.first else { return }
        reviewing = review
        if !review { lib.reviewAdditions = [] }
        track = false
        trackable = nil
        source = first.hasDirectoryPath ? first : first.deletingLastPathComponent()
        let folders = Set(roots.map { $0.hasDirectoryPath ? $0 : $0.deletingLastPathComponent() })
        probing?.cancel()
        selection.reset()
        self.roots = roots
        message = nil
        checking = true
        probing = Task {
            let cards = await Self.cards(folders)
            guard !Task.isCancelled else { return }
            show(roots, cards: cards, folderCount: folders.count, review: review)
            if !review, cards.isEmpty, roots.count == 1, first.hasDirectoryPath,
               let folder = try? await Library.checkedFolder(first), !Task.isCancelled {
                trackable = folder
            }
        }
    }

    private func show(_ roots: [URL], cards: Set<URL>, folderCount: Int, review: Bool) {
        guard let first = roots.first else { return }
        let changed = cards != lib.importCards
        if changed { name = ""; addingPerson = false; picked = nil; subfolderChoice = nil; listPeople() }
        lib.offeredCard = nil
        lib.importCards = cards
        checking = false
        importing.open(removable: !cards.isEmpty, review: review)
        if review {
            if lib.sheet == .ingest { lib.reviewAdditions = roots }
            selection.review(roots, folderCount: folderCount)
            return
        }
        if roots.count == 1, first.path == "/" || first.path == URL.homeDirectory.path {
            selection.reset()
            message = "Choose a photo folder inside this location."
            return
        }
        selection.scan(roots, folderCount: folderCount, in: lib)
    }

    private func chooseFiles() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = Imaging.extensions.compactMap { UTType(filenameExtension: $0) }
        if panel.runModal() == .OK { select(panel.urls) }
    }

    private func chooseDestination(_ choice: Binding<URL?>) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = "Choose"
        if panel.runModal() == .OK { choice.wrappedValue = panel.url; message = nil }
    }

    private func submit() {
        guard !selection.scanning, selection.selectedCount > 0, lib.job == nil else { return }
        guard !copy || destination != nil && shortage == nil else { return }
        lib.ingest(selection.selectedFiles, destination: copy ? destination : nil, second: copy ? second : nil,
                   subfolder: subfolder,
                   listed: selection.files, known: selection.known, others: selection.others,
                   photographer: credit, reviewing: reviewing, saved: saved, tracking: track && !copy ? trackable : nil)
        guard lib.job != nil else { return }
        if !reviewing, lib.importCards.isEmpty {
            lib.recentSources = [source] + lib.recentSources.filter { $0 != source }.prefix(2)
        }
        lib.discardImport()
        lib.send(.grid)
    }
}
