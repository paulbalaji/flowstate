import Grain
import SwiftUI
import UniformTypeIdentifiers

private extension UTType {
    static let flowstate = UTType(exportedAs: "com.paulbalaji.flowstate.project", conformingTo: .data)
}

@MainActor @Observable
final class Projects {
    static var home: URL {
        ProcessInfo.processInfo.environment["FLOWSTATE_HOME"].map { URL(fileURLWithPath: $0) }
            ?? URL.applicationSupportDirectory.appending(path: "flowstate")
    }
    private let root = Projects.home
    /// This Mac has never had a project or an appearance, so the first page also asks for one.
    let firstOpen: Bool
    private(set) var library: Library?
    private(set) var list: ProjectList
    /// The entry of the open project.
    private(set) var current: ProjectRecord.ID?
    /// Shown when there is no Library to show it in.
    private(set) var message: String?
    private var loader: Task<Void, Never>?
    /// What is opening, for the screen and for what Stop says.
    private(set) var loading: String?
    var opening: Bool { loader != nil }
    /// The earlier project is becoming Photos. Nothing may change the list until its new one is here.
    private(set) var moving = false
    private var launchProject: URL?
    /// The project that is being backed up without being open.
    private(set) var backingUp: (name: String, task: Task<Void, Never>)?
    var busy: Bool { opening || backingUp != nil || library?.job != nil || library?.presenting == true || library?.drafting == true }
    var file: URL? { library?.project.file }
    var title: String { file?.deletingPathExtension().lastPathComponent ?? "Projects" }

    /// The projects macOS remembers. Test runs have a home of their own and neither read nor change them.
    private static var recent: NSDocumentController? { ProcessInfo.processInfo.environment["FLOWSTATE_HOME"] == nil ? .shared : nil }

    /// What every flowstate so far has left behind. Whatever can't be read counts as there.
    static func isFirstOpen(in home: URL, recents: [URL]) -> Bool {
        func missing(_ file: URL) -> Bool {
            var info = stat()
            return lstat(file.path, &info) != 0 && errno == ENOENT
        }
        // 0.1.0 had another name and folder. Up to 0.6.0 each start made a catalogue, and since 0.7.0 there is a list.
        let files = [home.deletingLastPathComponent().appending(path: "Silvergrain").appending(path: EarlierProject.name), home.appending(path: "Projects")]
        // Each start since 0.9.0 that wasn't a first one has set the second.
        let settings = [ChosenAppearance.setting, AfterExport.converted]
        return recents.isEmpty && !EarlierProject.exists(in: home) && files.allSatisfy(missing)
            && settings.allSatisfy { UserDefaults.standard.object(forKey: $0) == nil }
    }

    init(library: Library? = nil) {
        let remembered = library != nil ? [] : Self.recent?.recentDocumentURLs ?? []
        // Before the list, which puts a damaged file aside.
        firstOpen = library == nil && Self.isFirstOpen(in: root, recents: remembered)
        let recents = remembered.filter { ProjectList.wasProject($0) }
        list = ProjectList(home: root, recents: recents)
        if let library { self.library = library }
        else if EarlierProject.exists(in: root) {
            (loading, moving) = ("Photos", true)
            loader = Task { [list] in
                do {
                    self.list = try await EarlierProject.move(list, to: Self.projectFolder)
                    (loader, moving) = (nil, false)
                    resume()
                } catch {
                    // The move can save Photos before it fails to retire the earlier file.
                    self.list = ProjectList(home: root, recents: recents)
                    (loader, moving) = (nil, false)
                    launchProject = nil
                    message = error.localizedDescription
                }
            }
            showProgressIfSlow()
        } else { resume() }
        started = true
        NotificationCenter.default.addObserver(self, selector: #selector(willTerminate), name: NSApplication.willTerminateNotification, object: nil)
    }

    @objc private func willTerminate(_ notification: Notification) {
        forgetRemoved()
        remember()
        // Quitting is no crash, however long the drive takes.
        list.settle()
    }

    private func resume() {
        if let url = launchProject { launchProject = nil; open(url) }
        else if let unfinished = list.takeUnfinished() { message = "\(unfinished.name) didn’t finish opening last time." }
        else if let last = list.records.first { open(last) }
    }

    // MARK: The screen with every project

    var dropping = false
    /// Asked for while a project is open. Without one it shows anyway.
    private var wall = false
    var showsWall: Bool { wall || library == nil }
    /// What each drive last answered.
    private(set) var places: [ProjectRecord.ID: ProjectPlace] = [:]
    private(set) var mounted = Set<String>()
    /// Can come back until the screen closes.
    private(set) var removed: ProjectRecord?
    /// The screen stays until opening takes long enough to say so. At the start it must not flash up.
    private(set) var opensFromWall = false
    private var started = false
    private(set) var slow = false
    private var loadingRecord: ProjectRecord.ID?
    var loadingPicture: URL? { loadingRecord.flatMap { list[$0]?.picture == nil ? nil : list.picture($0) } }
    /// Import or Export, which keep their choices and come back with the project.
    private var page: Page?
    var canShowWall: Bool {
        guard !showsWall, !opening, let library else { return false }
        return !library.presenting || library.onTransferPage && !library.asking && library.job == nil
            && (library.sheet != .export || library.exportSummary == nil)
    }

    func showWall() {
        guard canShowWall, let library, library.keepEverything() else { return }
        // Keep Try Again in reach if a queued edit is refused.
        if library.project.saves.running {
            Task {
                do { try await library.project.saves.drain() }
                catch { return } // The workspace is showing Try Again.
                if self.library === library { showWall() }
            }
            return
        }
        if library.onTransferPage { (page, library.sheet) = (library.page, nil) }
        library.savePosition()
        message = nil
        remember()
        draw()
        wall = true
    }

    func closeWall() {
        guard let library, !opening else { return }
        let page = page
        leaveWall()
        if let page { library.show(page) }
    }

    private func leaveWall() {
        (wall, message, page) = (false, nil, nil)
        forgetRemoved()
    }

    /// Undo is over, so the picture can go too.
    private func forgetRemoved() {
        if let removed { list.deletePicture(removed.id) }
        removed = nil
    }

    /// Why no other project can open now.
    var locked: String? {
        guard showsWall else { return nil }
        if let backingUp { return "Finish backing up \(backingUp.name) before switching projects" }
        guard let library else { return nil }
        if library.job != nil {
            let work = library.unfinished?.kind.rawValue ?? "the current operation"
            return "Finish \(work) before switching projects"
        }
        return library.presenting ? "Go back to \(title) first. It has a message for you." : nil
    }

    /// Asks every drive at once. None of them can hold up the screen.
    func look() {
        mounted = ProjectList.mountedDrives()
        for record in list.records {
            Task {
                let isCurrent = current == record.id
                let place = await ProjectList.find(record) { record in
                    let place = ProjectList.look(for: record)
                    if !isCurrent, case .ready(let file, _) = place, Project.isNewer(file) { return .newer }
                    return place
                }
                places[record.id] = place
                if !list.hasEarlier, case .ready(let file, let found) = place { list.update(record, seen: file, found) }
            }
        }
        fill()
    }

    /// Projects from before this screen have no picture yet. Each is read once in the background, one after the other.
    private var filling: (file: URL, reader: Task<Void, Never>)?
    private var unreadable = Set<ProjectRecord.ID>()

    private func fill() {
        guard filling == nil, !opening, !list.hasEarlier,
              let record = list.records.first(where: { $0.summary == nil && $0.id != current && !unreadable.contains($0.id) }) else { return }
        let root = root, picture = list.picture(record.id), extras = list.extras(record.id)
        // A record that fails is tried again after the next start.
        unreadable.insert(record.id)
        filling = (record.file, Task {
            var read: (ProjectSummary, String?)?
            if let (record, file) = try? await locate(record), !Task.isCancelled {
                let reader = Task.detached(priority: .utility) { try Self.read(record, at: file, root: root, picture: picture, extras: extras) }
                read = try? await withTaskCancellationHandler { try await reader.value } onCancel: { reader.cancel() }
            }
            // Opened in the meantime: that knows better.
            if let read, list[record.id]?.summary == nil {
                list.update(record.id, read.0)
                if let key = read.1 { list.update(record.id, picture: key) }
            }
            // Removed from the list for good while it was read.
            if list[record.id] == nil, removed?.id != record.id { list.deletePicture(record.id) }
            if Task.isCancelled { unreadable.remove(record.id) }
            filling = nil
            if showsWall { fill() }
        })
    }

    nonisolated private static func read(_ record: ProjectRecord, at file: URL, root: URL, picture: URL, extras: URL) throws -> (ProjectSummary, String?) {
        let photos = try Project.read(file, cache: root)
        let imaging = Imaging(previews: root.appending(path: "Previews")), drawn = try imaging.projectPicture(photos)
        try Task.checkCancellation()
        guard record.matches(ProjectIdentity(at: file)) else { throw problem(record, .missing) }
        try drawn?.jpeg?.write(to: picture, options: .atomic)
        if let choice = drawn?.extras { try? ProjectExtras.save(choice, to: extras, imaging) }
        return (ProjectSummary(photos), drawn?.key)
    }

    func choose(_ record: ProjectRecord) {
        guard !opening else { return }
        if record.id == current { return closeWall() }
        guard locked == nil else { return }
        if places[record.id] == .missing { choose(create: false, replacing: record) } else { open(record) }
    }

    func remove(_ record: ProjectRecord) {
        guard record.id != current, let record = list.remove(record.id) else { return }
        forgetRemoved()
        (removed, message) = (record, nil)
    }

    func undoRemove() {
        guard let removed else { return }
        list.restore(removed)
        self.removed = nil
    }

    func backUp(_ record: ProjectRecord) {
        let panel = Self.backupPanel(record.name)
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        backUp(record, to: destination)
    }

    func backUp(_ record: ProjectRecord, to destination: URL) {
        guard backingUp == nil else { return }
        message = nil
        backingUp = (record.name, Task {
            let text: String
            do {
                let (record, file) = try await locate(record)
                try await Project.backup(record, at: file, to: destination)
                text = "Verified backup · \(destination.lastPathComponent)"
            } catch { text = error.localizedDescription }
            // Stop has already said so.
            guard !Task.isCancelled else { return }
            backingUp = nil
            say(text)
        })
    }

    /// Never waits for the drive.
    func stopBackup() {
        guard let backingUp else { return }
        backingUp.task.cancel()
        self.backingUp = nil
        say("Stopped backing up \(backingUp.name).")
    }

    /// Library is on screen, so this project opens.
    func shown() {
        list.settle()
        draw()
    }

    @ObservationIgnored private(set) var drawing: Task<Void, Never>?
    /// The photos in the file beside the picture of the open project, once it is known to be up to date.
    @ObservationIgnored private var extras: [Photo.ID]?

    /// Renews the picture of the open project behind everything else. Nothing waits for it.
    func draw() {
        guard let library, let current else { return }
        let photos = library.photos, imaging = library.viewer, file = list.picture(current), others = list.extras(current), before = drawing
        drawing = Task {
            // One after the other, so that the latest photos win.
            await before?.value
            let known = list[current]?.picture
            let drawn = await Task.detached(priority: .utility) { () -> Result<ProjectPicture?, Error> in
                Result {
                    let known = FileManager.default.fileExists(atPath: file.path) ? known : nil
                    let picture = try imaging.projectPicture(photos, unless: known)
                    try picture?.jpeg?.write(to: file, options: .atomic)
                    return picture
                }
            }.value
            guard case .success(let picture) = drawn else { return list.deleteExtras(current) }
            let key = picture?.key
            // Without anything to draw from, the picture from before stays. Unless every photo is rejected or gone.
            let empty = photos.allSatisfy { $0.flag == .reject }
            if key != nil || empty { list.update(current, picture: key) }
            if empty || list[current] == nil { return list.deletePicture(current) }
            // The picture is on screen by now.
            guard let choice = picture?.extras,
                  (try? await Task.detached(priority: .utility) { try ProjectExtras.save(choice, to: others, imaging) }.value) != nil,
                  list[current] != nil else { return list.deleteExtras(current) }
            if current == self.current { extras = choice.photos }
        }
    }

    private func remember() {
        guard let library, let current else { return }
        list.update(current, ProjectSummary(library.photos, folders: library.originalFolders))
        // Quitting has no time for a new picture, but a rejected photo must not stay as the only one.
        if library.photos.allSatisfy({ $0.flag == .reject }) {
            list.update(current, picture: nil)
            list.deletePicture(current)
        }
        // Nor may one that was rejected or removed turn up in it again.
        if extras.map(library.keeps) != true { list.deleteExtras(current) }
    }

    /// Where the user can see it: over the open project, or in the place of one.
    private func report(_ text: String) {
        if let library, !wall { library.error = text } else { message = text }
    }

    /// How something ended, over the open project or in the place of one.
    private func say(_ text: String) {
        if let library, !wall { library.status = text } else { message = text }
    }

    // The background task owns the connection until the backup and upgrade
    // are complete. Only the main actor uses it after the handover.
    @concurrent private static func prepare(_ file: URL, for record: ProjectRecord?, root: URL, create: Bool) async throws -> sending (Project, ProjectIdentity?, Data?, [Photo], ProjectSummary, [URL], [SavedFilter], Library.InitialIndex) {
        let path = create ? file : file.standardizedFileURL.resolvingSymlinksInPath()
        try Task.checkCancellation()
        let db = try Project.open(path, cache: root, create: create)
        try Task.checkCancellation()
        let identity = ProjectIdentity(at: db.file)
        // The drive could have changed since it was asked.
        if let record, !record.matches(identity) { throw problem(record, .missing) }
        let photos = try db.loadUpdated()
        try Task.checkCancellation()
        let bookmark = try? db.file.bookmarkData()
        let index = Library.InitialIndex(db, photos)
        let summary = ProjectSummary(photos, folders: index.folders.originalFolders(photos))
        return try (db, identity, bookmark, photos, summary, db.trackedFolders(), db.savedFilters(), index)
    }

    private func showProgressIfSlow() {
        Task { [loader] in
            try? await Task.sleep(for: .milliseconds(250))
            if self.loader == loader { slow = true }
        }
    }

    func stopOpening() {
        guard let loader, !moving else { return }
        loader.cancel()
        self.loader = nil
        launchProject = nil
        library?.reopen()
        list.settle()
        say("Stopped opening \(loading ?? "the project").")
    }

    func open(_ record: ProjectRecord) { open(record.file, record: record) }

    /// The file of a project, and the entry that knows it by now.
    private func locate(_ record: ProjectRecord) async throws -> (ProjectRecord, URL) {
        let place = await ProjectList.find(record)
        guard case .ready(let file, let found) = place else { throw Self.problem(record, place) }
        return (list.update(record, seen: file, found), file)
    }

    nonisolated private static func problem(_ record: ProjectRecord, _ place: ProjectPlace) -> Failure {
        let drive = record.drive.map { "“\($0)”" } ?? "The drive"
        let text = switch place {
        case .disconnected: "\(record.name) is on \(drive), which isn’t connected."
        case .stalled: "\(record.name) didn’t open. \(drive) isn’t responding."
        default: "The file of \(record.name) wasn’t found."
        }
        return Failure(text)
    }

    /// `record` is the entry that was chosen. Its file may have moved.
    func open(_ url: URL, create: Bool = false, restoring backup: URL? = nil, record: ProjectRecord? = nil, repairing: ProjectRecord.ID? = nil, importing urls: [URL] = []) {
        // Finder can deliver a project while the last one is opening.
        if opening, library == nil, !create { launchProject = url; return }
        // The outgoing save can fail while the native name field is open
        // or just after Create. Keep the confirmed destination in either case.
        func keepNewProject() -> Bool {
            guard create, let library, library.saveFailure != nil else { return false }
            library.createAfterRetry = { [weak self] in self?.open(url, create: true, importing: urls) }
            return true
        }
        if keepNewProject() { return }
        guard !busy else {
            report("Finish the current operation before switching projects.")
            return
        }
        // Before reading, in case it is the same project again.
        if let library, !library.close() { return }
        loading = record?.name ?? url.deletingPathExtension().lastPathComponent
        loadingRecord = record?.id
        (message, slow, opensFromWall) = (nil, false, started && showsWall)
        if let record { list.begin(record.id) }
        loader = Task {
            defer {
                if !Task.isCancelled {
                    loader = nil
                    if let url = launchProject {
                        launchProject = nil
                        open(url)
                    }
                }
            }
            do {
                if let library {
                    try await library.project.saves.drain()
                    try Task.checkCancellation()
                    try library.project.hold(true)
                }
                // Its first save must not meet a reader.
                filling?.reader.cancel()
                if let filling, filling.file.path == url.path { await filling.reader.value }
                if let backup { try await Project.restore(from: backup, to: url) }
                try Task.checkCancellation()
                var (seen, file) = (record, url)
                if let record {
                    (seen, file) = try await locate(record)
                    try Task.checkCancellation()
                }
                let (db, identity, bookmark, photos, summary, folders, filters, index) = try await Self.prepare(file, for: seen, root: root, create: create)
                try Task.checkCancellation()
                let next = Library(project: db, loaded: photos, folders: folders, filters: filters, prepared: index)
                draw()
                library?.clearUndo()
                library?.savePosition()
                library?.heldPanel = nil
                remember()
                if !urls.isEmpty {
                    next.droppedFiles = urls
                    next.show(.importing)
                }
                library = next
                let id = list.opened(db.file, identity: identity, bookmark: bookmark, replacing: record?.id ?? repairing)
                (current, extras) = (id, nil)
                // Only Library on screen proves that it opens.
                list.begin(id)
                list.update(id, summary)
                leaveWall()
                Self.recent?.noteNewRecentDocumentURL(db.file)
            } catch {
                guard !Task.isCancelled else { return }
                library?.reopen()
                list.settle()
                if !keepNewProject() { report(error.localizedDescription) }
            }
        }
        showProgressIfSlow()
    }

    /// From the request until the panel has closed. A second Return can come before it opens.
    private var choosing = false

    /// `replacing` is the tile whose file is gone.
    func choose(create: Bool, replacing: ProjectRecord? = nil, importing urls: [URL] = []) {
        guard !busy, !choosing else { return }
        choosing = true
        // Once the key, click or drop is done. The run loop opens it, because the main queue would stand still behind a panel of its own.
        RunLoop.main.perform { [self] in
            MainActor.assumeIsolated {
                defer { choosing = false }
                if firstOpen { ChosenAppearance.settle() }
                let panel: NSSavePanel = create ? NSSavePanel() : NSOpenPanel()
                panel.title = create ? "New Project" : "Open Project"
                panel.allowedContentTypes = [.flowstate]
                if create {
                    panel.directoryURL = Self.projectFolder
                    panel.nameFieldStringValue = Self.suggestion(urls) + ".flowstate"
                    panel.prompt = "Create"
                    panel.message = "Choose a new file. Edits and collections are saved automatically. Originals stay in place."
                } else if let replacing { panel.message = "The file of \(replacing.name) wasn’t found. Choose it here." }
                if panel.runModal() == .OK, let file = panel.url {
                    open(file, create: create, repairing: replacing?.id, importing: urls)
                }
            }
        }
    }

    func chooseClassic() {
        guard let library, !busy || library.sheet == .ingest && library.job == nil else { return }
        let panel = NSOpenPanel()
        panel.title = "Import Lightroom Catalogue"
        panel.message = "Choose a Lightroom Classic catalogue to review. Originals stay in place."
        panel.allowedContentTypes = [UTType(filenameExtension: "lrcat") ?? .data]
        panel.prompt = "Review"
        if panel.runModal() == .OK, let file = panel.url { library.reviewClassic(file) }
    }

    private static func backupPanel(_ name: String) -> NSSavePanel {
        let panel = NSSavePanel()
        panel.title = "Back Up Project"
        panel.allowedContentTypes = [.flowstate]
        panel.nameFieldStringValue = name + " Backup.flowstate"
        panel.message = "Save a private copy of the project, including edits and file paths. Back up originals separately. Choose a new name."
        return panel
    }

    func backup() {
        guard let library, !busy else { return }
        let panel = Self.backupPanel(title)
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        library.run {
            library.workingFile = destination.lastPathComponent
            library.status = "Backing up project…"
            try await library.project.saves.drain()
            try await library.project.backup(to: destination)
            try Task.checkCancellation()
            library.status = "Verified backup · \(destination.lastPathComponent)"
        }
    }

    func restore() {
        guard !busy else { return }
        let source = NSOpenPanel()
        source.title = "Restore Project"
        source.allowedContentTypes = [.flowstate]
        source.message = "Choose a backup to restore as a separate project."
        guard source.runModal() == .OK, let backup = source.url else { return }
        let output = NSSavePanel()
        output.title = "Save Restored Project"
        output.nameFieldStringValue = backup.deletingPathExtension().lastPathComponent + " Restored.flowstate"
        output.allowedContentTypes = [.flowstate]
        output.message = "Choose a new name. The backup and existing projects stay in place."
        guard output.runModal() == .OK, let file = output.url else { return }

        open(file, restoring: backup)
    }

    func exportMetadata() {
        guard let library, !busy else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = title + ".flowstate.json"
        panel.title = "Export Project Metadata"
        panel.message = "Includes all photos, file paths, EXIF details and edits. Keep this file private. Choose a new filename."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let records = library.photos
        let filters = library.savedFilters
        library.run {
            library.workingFile = url.lastPathComponent
            library.status = "Exporting project metadata…"
            let writer = Task.detached(priority: .utility) {
                try Project.exportMetadata(records, filters: filters, to: url)
            }
            try await withTaskCancellationHandler { try await writer.value } onCancel: { writer.cancel() }
            try Task.checkCancellation()
            library.status = "Exported metadata for \(PhotoCount(records).label)"
        }
    }
}

struct ProjectActions: View {
    let projects: Projects
    /// Nil while its photos are not on screen.
    let library: Library?

    var body: some View {
        Group {
            if let library, library.develop {
                Button("New Snapshot…") { library.beginSnapshot() }.keyboardShortcut("n").disabled(!library.canVersion)
            }
            Button("New Project…") { projects.choose(create: true) }
                .keyboardShortcut("n", modifiers: [.option, .command])
            if let library {
                Button("Create Virtual Copy") { library.createCopy() }.keyboardShortcut("'").disabled(!library.canVersion)
                Button(library.active?.virtualCopy == nil ? "Remove Photo from Project…" : "Remove Virtual Copy…") {
                    library.askToRemove()
                }.disabled(!library.canVersion)
            }
            Button("Open Project…") { projects.choose(create: false) }.keyboardShortcut("o")
        }.disabled(projects.busy)
        // Also during an export, to look something up.
        Button("Projects…") { projects.showWall() }.keyboardShortcut("o", modifiers: [.shift, .command]).disabled(!projects.canShowWall)
        Divider()
        Group {
            Button("Back Up Project…") { projects.backup() }.disabled(library == nil)
            Button("Restore Project…") { projects.restore() }
            Divider()
            if let library {
                Button("Track Folder…") { library.chooseTrackedFolder() }
                Button(library.checkingOriginals ? "Stop Checking Originals" : "Check Originals") {
                    if library.checkingOriginals { library.monitor?.cancel() }
                    else { library.monitor?.request(verifyAll: true) }
                }.disabled(library.photos.isEmpty)
            }
            Button("Find Exported Edit…") { library?.chooseExport() }.disabled(library?.toolOpen != false)
            Button("Locate Original…") {
                if let library, let photo = library.active { library.locateOriginal(photo) }
            }.disabled(library?.current == nil)
            Button("Find Originals…") { library?.sheet = .findOriginals }.disabled(library?.selected.isEmpty != false)
            Button("Export Project Metadata…") { projects.exportMetadata() }.disabled(library?.photos.isEmpty != false)
        }.disabled(projects.busy)
    }
}

// Local viewing preferences only. A photo key distinguishes virtual copies,
// the digest distinguishes an original from a new file at the same path.
struct ProjectPosition: Codable {
    static func read(_ project: Project) -> Self? {
        func saved(_ key: String?) -> Self? {
            guard let key, let data = UserDefaults.standard.data(forKey: key) else { return nil }
            return try? JSONDecoder().decode(Self.self, from: data)
        }
        return saved(project.positionKey) ?? project.upgrade.flatMap { saved(project.positionKey(for: $0.previous)) }
    }

    let scope: Scope
    let includeSubfolders: Bool
    let filter: SavedFilter
    let ordering: Ordering
    let photo: Photo.ID?
    let digest: String?
    let develop: Bool
    let index: Int
    let next, previous: Photo.ID?
    let scroll: Double?
    let targetCollection: String?
}

extension Library {
    func savePosition() {
        guard let key = project.positionKey else { return }
        let index = visibleIndex(current)
        let position = ProjectPosition(scope: scope, includeSubfolders: includeSubfolders, filter: filter,
                                       ordering: ordering, photo: current, digest: active?.digest,
                                       develop: develop, index: index ?? 0, next: neighbor(1)?.id,
                                       previous: neighbor(-1)?.id, scroll: gridPosition, targetCollection: targetCollection)
        if let data = try? JSONEncoder().encode(position) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }
}
