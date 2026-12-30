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

/// The project keeps the choices and the scan, even without a window.
@MainActor @Observable final class ImportDraft {
    let selection = ImportSelection()
    // SwiftUI can start the estimate after the check that chose the folders has left its task.
    @ObservationIgnored var testDrives = [URL]()
    var source = URL.picturesDirectory
    var picked: URL?
    var addingPerson = false
    var changing = false
    var second: URL?
    var importing = ImportMode()
    var name = ""
    var subfolderChoice: Bool?
    var message: String?
    var reviewing = false
    var trackable: URL?
    var track = false
    @ObservationIgnored var probing: Task<Void, Never>?
    var checking = false
    var roots = [URL]()
    var mounts = 0

    private let keyboard: WorkspaceKeys.Focus
    init(keyboard: WorkspaceKeys.Focus) { self.keyboard = keyboard }

    enum Area { case photos, names, newName }
    var area = Area.photos
    private(set) var field: WorkspaceKeys.Typing?

    var people = [String]()
    var destinations = [String: CardImport.Destination]()

    // The first key can arrive before SwiftUI has put the page on screen.
    func opened(in lib: Library) {
        field = nil
        area = .photos
        if lib.project.saves.running {
            Task {
                destinations = (try? await lib.project.saves.perform { try $0.importDestinations() }) ?? [:]
                people = PhotographerList.people(lib.photos, known: lib.credits + destinations.keys)
            }
        } else { destinations = (try? lib.project.importDestinations()) ?? [:] }
        people = PhotographerList.people(lib.photos, known: lib.credits + destinations.keys)
    }

    func choose(_ person: String) {
        (addingPerson, name, area) = (false, person, .names)
    }

    func add() {
        (addingPerson, name, area) = (true, "", .photos)
        field = WorkspaceKeys.Typing(keyboard)
    }

    func handle(_ event: NSEvent, in lib: Library) -> Bool {
        let flags = event.modifierFlags
        guard !roots.isEmpty || message != nil || lib.offeredCard != nil || !lib.reviewAdditions.isEmpty || !lib.droppedFiles.isEmpty,
              flags.isDisjoint(with: [.command, .control, .option]) else { return false }
        switch event.keyCode {
        case 48:
            guard !lib.keyboard.reachesAll() else { return false }
            if flags.contains(.shift) {
                guard area != .photos else { return false }
                area = .photos
            } else {
                guard area == .photos else { area = .photos; return false }
                if people.isEmpty { field = WorkspaceKeys.Typing(keyboard) }
                else { area = .names }
            }
        case 125, 126:
            guard area == .names || area == .newName else { return false }
            let step = event.keyCode == 126 ? -1 : 1
            let choices = [""] + people
            if area == .newName {
                if step < 0 { area = .names }
            } else if let index = choices.firstIndex(of: name.trimmingCharacters(in: .whitespacesAndNewlines)) {
                if choices.indices.contains(index + step) { choose(choices[index + step]) }
                else if step > 0 { area = .newName }
            } else { choose("") }
        case 36, 49, 76:
            guard area == .newName else { return false }
            add()
        default: return false
        }
        return true
    }

    func disconnected() {
        probing?.cancel()
        checking = false
        selection.reset()
        trackable = nil
        reviewing = false
        roots = []
        message = "Drive disconnected."
    }
}

struct ImportWorkspace: View {
    @Environment(\.workspaceAppearance) private var appearance
    /// The cards that hold these folders. The checks have none to put in.
    static var cards = CardImport.sources
    let lib: Library
    let projects: Projects
    @Bindable var draft: ImportDraft
    private struct Check: Equatable { let saved: CardImport.Destination?, mount: Int }
    @ViewState private var checked: (saved: CardImport.Destination, available: Bool)?
    @ViewState private var enteringCredit = false
    @ViewState private var regular: String?
    @ViewState private var overPeople = false
    @ViewState private var space = [URL: CardImport.Space]()
    @ViewState private var shortage: String?
    @ViewState private var sameDrive: String?
    @ViewState private var dropping = false

    private var selection: ImportSelection { draft.selection }
    private var copy: Bool { draft.importing.copy }

    private var credit: String { draft.name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var saved: CardImport.Destination? {
        guard copy, draft.picked == nil else { return nil }
        return draft.destinations[credit] ?? draft.destinations[""]
    }
    /// Nothing until the saved folder has been found.
    private var available: Bool? { checked?.saved == saved ? checked?.available : nil }
    private var destination: URL? { draft.picked ?? (available == true ? saved?.folder : nil) }
    private var byPhotographer: Bool {
        !credit.isEmpty && (draft.subfolderChoice ?? draft.destinations[credit]?.subfolder ?? true)
    }

    private var photographer: some View {
        HStack(spacing: 4) {
            SectionTitle("Photographer")
            OpeningField(text: $draft.name, editing: $enteringCredit,
                         placeholder: "From the photo", request: draft.field)
                .accessibilityLabel("Photographer")
        }
        .padding(.horizontal, 7).frame(height: 24).chip(.well)
        .focusRing(enteringCredit)
    }

    private func photographers(rows: Int) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            SectionTitle("Photographer").accessibilityAddTraits(.isHeader)
            PhotographerList(draft: draft, regular: regular, rows: rows, reachesAll: lib.keyboard.reachesAll())
                .onHover { overPeople = $0 }
        }
    }

    /// Nobody's place in the list changes under the pointer or once someone has been chosen.
    private func findRegular() async {
        regular = nil
        guard !draft.people.isEmpty, !selection.scanning, !selection.files.isEmpty else { return }
        let found = await CardImport.regular(selection.files, in: lib.photos)
        guard !Task.isCancelled, let found, let place = draft.people.firstIndex(of: found) else { return }
        regular = found
        if draft.name.isEmpty, !draft.addingPerson, !overPeople { draft.people.insert(draft.people.remove(at: place), at: 0) }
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
        if draft.importing.staysOnCard { return "Your photos stay on this card. flowstate can’t open them once it’s removed or erased." }
        return copy ? "Copies and checks each file. Identical files are skipped." : "Leaves your files where they are."
    }

    private func size(_ bytes: Int64) -> String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }

    private func estimate(_ folder: URL, to target: URL) -> some View {
        let title = "To " + target.folderLabel
        let amount = space[folder].map { estimate in
            let count = photoCountLabel(estimate.count, files: estimate.count + estimate.pairs)
            let copies = (estimate.upper ? "Up to " : "") + count + ", " + size(estimate.bytes)
            guard let free = estimate.free else { return copies }
            return copies + (estimate.pairs > 0 ? "\n" : ", ") + size(free) + " free"
        } ?? "Checking…"
        return Text(title + "\n" + amount).help(target.path + "\n" + amount)
    }

    @ViewBuilder private var summary: some View {
        VStack(alignment: .leading, spacing: 5) {
            let selected = photoCountLabel(selection.selectedCount, files: selection.selectedCount + selection.selectedPairs)
            Text("Selected " + selected + (selection.selectedBytes.map { ", " + size($0) } ?? ""))
            if copy, let destination, let target {
                Text("Estimated copies").foregroundStyle(appearance.caption)
                estimate(destination, to: target)
                if sameDrive == nil, let second = draft.second, let folder = try? CardImport.destination(in: second, photographer: subfolder) {
                    estimate(second, to: folder)
                }
            } else if copy { Text("Choose a destination folder") }
        }
    }

    /// What decides whether the copies fit.
    private struct Room: Equatable {
        let listing: ObjectIdentifier, mounts: Int, count: Int, bytes: Int64?, folders: [URL], subfolder: String?
    }
    private struct Listed: Equatable { let listing: ObjectIdentifier, scanning: Bool }

    private var room: Room {
        Room(listing: selection.listing, mounts: draft.mounts, count: selection.selectedCount, bytes: selection.selectedBytes,
             folders: [destination, draft.second].compactMap { $0 }, subfolder: subfolder)
    }

    private func choices(_ height: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 0) {
                mode("Add", enabled: false)
                mode("Copy", enabled: true)
            }
            Text(meaning).foregroundStyle(draft.importing.staysOnCard ? Color.ink : appearance.caption)
                .fixedSize(horizontal: false, vertical: true)
            Hairline()
            Group {
                if draft.people.isEmpty { photographer } else { photographers(rows: height < 640 ? 2 : 6) }
            }
            .id(copy)
        }
        .padding(Style.edge)
    }

    // Check hardware off the main thread, once per choice. Import checks the actual
    // set of selected files again before it creates either destination.
    private struct Drives: Equatable, Sendable {
        let first: URL?, second: URL?, source: URL?, mounts: Int

        @concurrent func warning() async -> String? {
            guard let second else { return nil }
            if let first, (try? CardImport.checkDrives(second, nil, cards: [first])) == nil {
                return "Second copy is on the first copy’s drive. Choose another drive."
            }
            if let source, (try? CardImport.checkDrives(second, nil, cards: [source])) == nil {
                return "Second copy is on the originals’ drive. Choose another drive."
            }
            return nil
        }
    }

    private var copyPanel: some View {
        let drives = Drives(first: destination, second: draft.second, source: draft.roots.count == 1 ? draft.source : nil, mounts: draft.mounts)
        return VStack(alignment: .leading, spacing: 0) {
            Hairline()
            SectionTitle("Destination").accessibilityAddTraits(.isHeader).padding(.horizontal, Style.edge).frame(height: 30)
            HStack {
                Label(destination?.folderLabel ?? "Choose a folder", systemImage: "folder")
                    .lineLimit(1).truncationMode(.middle).help(destination?.path ?? "Choose a folder")
                Spacer(minLength: 0)
                Button(draft.changing ? "Done" : destination == nil ? "Choose…" : "Change…") { draft.changing.toggle() }
                    .accessibilityLabel(draft.changing ? "Close destination folders" : "Change destination")
            }
            .contentShape(Rectangle())
            .onTapGesture { if destination == nil { draft.changing = true } }
            .padding(.horizontal, Style.edge)
            if draft.changing {
                ImportBrowser(folder: Binding(get: { destination ?? .picturesDirectory }, set: { draft.picked = $0 }),
                              title: "Folders", importKeyboard: lib.keyboard, selected: destination != nil)
                    .frame(height: 212)
            }
            Toggle("Create photographer subfolder", isOn: Binding(
                get: { byPhotographer }, set: { draft.subfolderChoice = $0 }
            )).disabled(credit.isEmpty).padding(.horizontal, Style.edge).padding(.top, 10)
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Button("Second copy…") { chooseDestination($draft.second) }
                        .help("Make another checked copy on a different drive")
                    if draft.second != nil {
                        Button { draft.second = nil } label: { Image(systemName: "xmark") }
                            .help("Remove second copy").accessibilityLabel("Remove second copy")
                    }
                }
                if let second = draft.second {
                    Text(second.folderLabel).font(.fileName(Style.small)).lineLimit(1).truncationMode(.middle).help(second.path)
                }
            }.padding(.horizontal, Style.edge).padding(.vertical, 8)
        }
        .background(appearance == .dark ? Color.panel : .clear)
        .task(id: drives) {
            sameDrive = nil
            let warning = await CardImport.$testDrives.withValue(draft.testDrives) { await drives.warning() }
            if !Task.isCancelled { sameDrive = warning }
        }
        .task(id: room) {
            shortage = nil
            space = [:]
            guard let destination else { return }
            let estimates = await CardImport.$testDrives.withValue(draft.testDrives) {
                await selection.estimate.space(selection.files, selected: selection.selectedFiles, first: destination, second: draft.second,
                                               photographer: subfolder, known: selection.known, library: lib.photos, engine: lib.worker, mounts: draft.mounts)
            }
            guard !Task.isCancelled else { return }
            space = estimates
            shortage = room.folders.compactMap { estimates[$0]?.shortage(in: $0) }.first
        }
    }

    /// What is still in the way of the import.
    private var obstacle: String? {
        if let message = draft.message { return message }
        if copy, let problem = sameDrive ?? shortage { return problem }
        if copy, available == false, destination == nil { return "Saved folder unavailable. Choose a destination." }
        if !selection.scanning && selection.selectedCount == 0 { return "Select photos to import." }
        return copy && destination != nil && target == nil ? "Enter a valid photographer folder name" : nil
    }

    private func empty(_ height: CGFloat) -> some View {
        ScrollView {
            VStack(spacing: 12) {
                Image(systemName: "folder.badge.plus").font(.system(size: 30)).foregroundStyle(appearance.caption)
                Text("Drop photos or a folder here").font(.system(size: Style.title, weight: .medium))
                Text("Insert a card or choose a source on the left.").foregroundStyle(appearance.caption)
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
                        if let trackable = draft.trackable {
                            if lib.trackingIncludes(trackable) {
                                Label("Tracked", systemImage: "checkmark").foregroundStyle(appearance.caption).padding(Style.edge)
                            } else {
                                VStack(alignment: .leading, spacing: 6) {
                                    Toggle("Track this folder", isOn: $draft.track)
                                    Text("New photos wait for your review").foregroundStyle(appearance.caption)
                                }.padding(Style.edge)
                            }
                        }
                    }
                }
            }.scrollBounceBehavior(.basedOnSize)
            if copy || selection.selectedPairs > 0 {
                Hairline()
                summary.font(.figures(Style.body)).lineSpacing(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, Style.edge).padding(.top, 8)
                    .task(id: selection.files.count) { await selection.measure() }
                    .id(selection.listing)
            }
            if let obstacle {
                Text(obstacle).lineLimit(2).truncationMode(.middle).help(obstacle)
                    .foregroundStyle(draft.message == nil && (!copy || sameDrive == nil && shortage == nil) ? appearance.caption : Color.warning)
                    .padding(.horizontal, Style.edge).padding(.top, 5)
            }
            Button(action: submit) {
                Text(photoCountLabel(selection.selectedCount, verb: "Import")).frame(maxWidth: .infinity)
            }
            .buttonStyle(StudioButtonStyle(primary: true, primaryFill: appearance.primaryFill))
            .disabled(lib.job != nil || selection.scanning || selection.selectedCount == 0 || (copy && (target == nil || shortage != nil || sameDrive != nil)))
            .padding(Style.edge)
        }
    }

    var body: some View {
        GeometryReader { area in
            HStack(spacing: appearance.frame.divider) {
                VStack(spacing: 0) {
                    ImportBrowser(folder: Binding(get: { draft.source }, set: { select([$0]) }), title: "Source",
                                  importKeyboard: lib.keyboard, selected: !draft.reviewing && !draft.roots.isEmpty, other: sourcePicker, foundCard: useCard,
                                  recent: lib.recentSources, sources: lib.importCards)
                    Button("Lightroom catalogue…") { projects.chooseClassic() }
                        .buttonStyle(PanelActionStyle()).padding(.horizontal, Style.edge).padding(.bottom, Style.edge)
                        .accessibilityLabel("Import Lightroom Catalogue…")
                }
                .frame(width: min(220, max(176, area.size.width * 0.16))).modifier(PanelSurface(appearance: appearance))
                if sourcePicker == nil {
                    empty(area.size.height - 2 * appearance.frame.edge).modifier(PanelSurface(appearance: appearance, dark: .clear))
                } else {
                    ImportGrid(selection: selection, project: projects.title, checking: draft.checking)
                        .modifier(PanelSurface(appearance: appearance,
                                               dark: appearance == .shell ? appearance.frame.background : .well, kind: .stage))
                    settings(area.size.height - 2 * appearance.frame.edge).frame(width: min(310, max(260, area.size.width * 0.24)))
                        .modifier(PanelSurface(appearance: appearance))
                }
            }.padding(appearance.frame.edge)
        }
        .foregroundStyle(Color.ink).background(appearance == .dark ? Color.well : .clear)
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
            guard draft.roots.isEmpty else { return }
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
        .onChange(of: copy && draft.second != nil, initial: true) { selection.secondCopy = copy && draft.second != nil }
        .task(id: Listed(listing: selection.listing, scanning: selection.scanning)) { await findRegular() }
        .task(id: Check(saved: saved, mount: draft.mounts)) {
            checked = nil
            guard let saved else { return }
            let available = await saved.available()
            if !Task.isCancelled { checked = (saved, available) }
        }
    }

    private func mode(_ title: String, enabled: Bool) -> some View {
        Button(title) { draft.importing.choose(copy: enabled); draft.track = false; draft.message = nil }
            .buttonStyle(ToolButtonStyle(active: copy == enabled, width: 48)).font(.system(size: Style.heading, weight: .medium))
            .help(enabled ? "Copy the photos into a folder and check each copy" : "Use the files where they are, without a second file")
    }

    private func useCard(_ card: URL) {
        guard draft.roots.isEmpty, !draft.reviewing, lib.sheet == .ingest else { return }
        select([card.appending(component: "DCIM", directoryHint: .isDirectory)])
    }

    private func select(_ roots: [URL], review: Bool = false) {
        guard let first = roots.first else { return }
        draft.reviewing = review
        if !review { lib.reviewAdditions = [] }
        draft.track = false
        draft.trackable = nil
        draft.source = first.hasDirectoryPath ? first : first.deletingLastPathComponent()
        let folders = Set(roots.map { $0.hasDirectoryPath ? $0 : $0.deletingLastPathComponent() })
        draft.probing?.cancel()
        selection.reset()
        let replacing = !draft.roots.isEmpty
        draft.roots = roots
        draft.message = nil
        draft.checking = true
        draft.probing = Task {
            let cards = await Self.cards(folders)
            guard !Task.isCancelled, lib.importDraft === draft else { return }
            show(roots, cards: cards, replacing: replacing, folderCount: folders.count, review: review)
            if !review, cards.isEmpty, roots.count == 1, first.hasDirectoryPath,
               let folder = try? await Library.checkedFolder(first), !Task.isCancelled {
                draft.trackable = folder
            }
        }
    }

    private func show(_ roots: [URL], cards: Set<URL>, replacing: Bool, folderCount: Int, review: Bool) {
        guard let first = roots.first else { return }
        if replacing, cards != lib.importCards {
            draft.name = ""
            draft.addingPerson = false
            draft.picked = nil
            draft.subfolderChoice = nil
            draft.opened(in: lib)
        }
        lib.offeredCard = nil
        lib.importCards = cards
        draft.checking = false
        draft.importing.open(removable: !cards.isEmpty, review: review)
        if review {
            if lib.sheet == .ingest { lib.reviewAdditions = roots }
            selection.review(roots, folderCount: folderCount)
            return
        }
        if roots.count == 1, first.path == "/" || first.path == URL.homeDirectory.path {
            selection.reset()
            draft.message = "Choose a photo folder inside this location."
            return
        }
        selection.scan(roots, folderCount: folderCount, in: lib)
    }

    // The empty screen has its own chooser. Keep the sidebar one after a disconnect.
    private var sourcePicker: (() -> Void)? {
        if draft.roots.isEmpty && draft.message == nil { return nil }
        return chooseFiles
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
        if panel.runModal() == .OK { choice.wrappedValue = panel.url; draft.message = nil }
    }

    private func submit() {
        guard !selection.scanning, selection.selectedCount > 0, lib.job == nil else { return }
        guard !copy || destination != nil && shortage == nil && sameDrive == nil else { return }
        CardImport.$testDrives.withValue(draft.testDrives) {
            let selected = selection.selectedFiles, partial = selection.shots.partial
            let files = copy || partial.isEmpty ? selected : selected.filter { !partial.contains($0) }
            lib.ingest(files, destination: copy ? destination : nil, second: copy ? draft.second : nil,
                       subfolder: subfolder,
                       listed: selection.files, known: selection.known, others: selection.others,
                       photographer: credit, reviewing: draft.reviewing, saved: saved, tracking: draft.track && !copy ? draft.trackable : nil)
        }
        guard lib.job != nil else { return }
        if !draft.reviewing, lib.importCards.isEmpty {
            lib.recentSources = [draft.source] + lib.recentSources.filter { $0 != draft.source }.prefix(2)
        }
        lib.sheet = nil
        lib.send(.grid)
    }
}
