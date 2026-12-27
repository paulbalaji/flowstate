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
    private var launchProject: URL?
    var busy: Bool { opening || library?.job != nil || library?.presenting == true || library?.drafting == true }
    var file: URL? { library?.catalogue.projectURL }
    var title: String { file?.deletingPathExtension().lastPathComponent ?? "Default catalogue" }

    init(library: Library? = nil) {
        // Test runs have a home of their own and must not list this Mac's projects.
        let recents = library != nil || ProcessInfo.processInfo.environment["FLOWSTATE_HOME"] != nil ? []
            : NSDocumentController.shared.recentDocumentURLs.filter { $0.pathExtension.lowercased() == "flowstate" }
        list = ProjectList(home: root, recents: recents)
        if let library { self.library = library }
        else if let unfinished = list.takeUnfinished() { message = "\(unfinished.name) didn’t finish opening last time." }
        else if let last = list.records.first { open(last) }
        // Closing the window ends the app too.
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: nil) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                // A number typed without Return counts too, even if another app is in front.
                if let entry = self.library?.keyboard.entry { entry.window?.makeFirstResponder(nil) }
                _ = self.library?.keepTool()
                self.remember()
                // Quitting is no crash, however long the drive takes.
                self.list.settle()
            }
        }
    }

    /// Library is on screen, so this project opens.
    func shown() { list.settle() }

    private func remember() {
        guard let library, let current else { return }
        list.update(current, ProjectSummary(library.photos, folders: library.originalFolders))
    }

    /// Where the user can see it: over the open project, or in the place of one.
    private func report(_ text: String) {
        if let library { library.error = text } else { message = text }
    }

    // The background task owns the connection until the backup and upgrade
    // are complete. Only the main actor uses it after the handover.
    @concurrent private static func prepare(_ file: URL, root: URL, create: Bool) async throws -> sending (Catalogue, Data?, [Photo], ProjectSummary, [URL], [SavedFilter], Library.InitialIndex) {
        let db: Catalogue
        if file.path == root.appending(path: "Catalogue.sqlite").path {
            // Opening must not bring back an empty one.
            guard FileManager.default.fileExists(atPath: file.path) else { throw Failure("The Default catalogue wasn’t found.") }
            db = try Catalogue(at: root)
        } else {
            let path = create ? file : file.standardizedFileURL.resolvingSymlinksInPath()
            try Task.checkCancellation()
            db = try Catalogue.project(path, cache: root, create: create)
        }
        try Task.checkCancellation()
        let photos = try db.loadUpdated()
        try Task.checkCancellation()
        let bookmark = try? db.projectURL?.bookmarkData()
        let index = Library.InitialIndex(db, photos)
        let summary = ProjectSummary(photos, folders: index.folders.originalFolders(photos))
        return try (db, bookmark, photos, summary, db.trackedFolders(), db.savedFilters(), index)
    }

    func stopOpening() {
        guard let loader else { return }
        loader.cancel()
        self.loader = nil
        launchProject = nil
        list.settle()
        let text = "The drive isn’t responding. The state of \(loading ?? "the project") is unknown."
        if let library { library.status = text }
        else { message = text }
    }

    func open(_ record: ProjectRecord) { open(record.file, record: record) }

    private static func problem(_ record: ProjectRecord, _ place: ProjectPlace) -> String {
        let drive = record.drive.map { "“\($0)”" } ?? "The drive"
        return switch place {
        case .disconnected: "\(record.name) is on \(drive), which isn’t connected."
        case .stalled: "\(record.name) didn’t open. \(drive) isn’t responding."
        default: "The file of \(record.name) wasn’t found."
        }
    }

    /// `record` is the entry that was chosen. Its file may have moved.
    func open(_ url: URL, create: Bool = false, restoring backup: URL? = nil, record: ProjectRecord? = nil) {
        // Finder can deliver a project while the last one is opening.
        if opening, library == nil, !create { launchProject = url; return }
        guard !busy else {
            report("Finish the current operation before switching projects.")
            return
        }
        // Before reading, in case it is the same project again.
        if let library, !library.keepTool() { return }
        loading = record?.name ?? url.deletingPathExtension().lastPathComponent
        message = nil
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
                if let backup { try await Catalogue.restore(from: backup, to: url) }
                try Task.checkCancellation()
                var file = url
                if let record {
                    let place = await ProjectList.find(record)
                    try Task.checkCancellation()
                    guard case .ready(let found) = place else { throw Failure(Self.problem(record, place)) }
                    file = found
                }
                let (db, bookmark, photos, summary, folders, filters, index) = try await Self.prepare(file, root: root, create: create)
                try Task.checkCancellation()
                let next = Library(catalogue: db, loaded: photos, folders: folders, filters: filters, prepared: index)
                library?.clearUndo()
                library?.savePosition()
                library?.stopMonitoring()
                library?.heldPanel = nil
                remember()
                library = next
                let id = list.opened(db.projectURL ?? list.defaultFile, identity: db.identity, bookmark: bookmark, replacing: record?.id)
                current = id
                // Only Library on screen proves that it opens.
                list.begin(id)
                list.update(id, summary)
                if let file = db.projectURL { NSDocumentController.shared.noteNewRecentDocumentURL(file) }
            } catch {
                guard !Task.isCancelled else { return }
                list.settle()
                report(error.localizedDescription)
            }
        }
    }

    func choose(create: Bool) {
        let panel: NSSavePanel = create ? NSSavePanel() : NSOpenPanel()
        panel.title = create ? "New Project" : "Open Project"
        panel.allowedContentTypes = [.flowstate]
        if create {
            panel.nameFieldStringValue = "Untitled.flowstate"
            panel.message = "Choose a new file. Edits and collections are saved automatically. Originals stay in place."
        }
        if panel.runModal() == .OK, let file = panel.url { open(file, create: create) }
    }

    func chooseClassic() {
        guard let library, !busy else { return }
        let panel = NSOpenPanel()
        panel.title = "Import Lightroom Catalogue"
        panel.message = "Choose a Lightroom Classic catalogue to review. Originals stay in place."
        panel.allowedContentTypes = [UTType(filenameExtension: "lrcat") ?? .data]
        panel.prompt = "Review"
        if panel.runModal() == .OK, let file = panel.url { library.reviewClassic(file) }
    }

    func backup() {
        guard let library, !busy else { return }
        let panel = NSSavePanel()
        panel.title = "Back Up Catalogue"
        panel.allowedContentTypes = [.flowstate]
        panel.nameFieldStringValue = title + " Backup.flowstate"
        panel.message = "Save a private copy of the catalogue, including edits and file paths. Back up originals separately. Choose a new name."
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        library.run {
            library.workingFile = destination.lastPathComponent
            library.status = "Backing up catalogue…"
            try await library.catalogue.backup(to: destination)
            try Task.checkCancellation()
            library.status = "Verified backup · \(destination.lastPathComponent)"
        }
    }

    func restore() {
        guard !busy else { return }
        let source = NSOpenPanel()
        source.title = "Restore Catalogue"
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
        panel.title = "Export Catalogue Metadata"
        panel.message = "Includes all photos, file paths, EXIF details and edits. Keep this file private. Choose a new filename."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let records = library.photos
        let filters = library.savedFilters
        library.run {
            library.workingFile = url.lastPathComponent
            library.status = "Exporting catalogue…"
            let writer = Task.detached(priority: .utility) {
                try Catalogue.exportMetadata(records, filters: filters, to: url)
            }
            try await withTaskCancellationHandler { try await writer.value } onCancel: { writer.cancel() }
            try Task.checkCancellation()
            library.status = "Exported metadata for \(photoCountLabel(records.count))"
        }
    }
}

struct ProjectActions: View {
    let projects: Projects
    var body: some View {
        if let library = projects.library, library.develop {
            Button("New Snapshot…") { library.beginSnapshot() }.keyboardShortcut("n").disabled(!library.canVersion)
        }
        Button("New Project…") { projects.choose(create: true) }
            .keyboardShortcut("n", modifiers: [.option, .command])
        if let library = projects.library {
            Button("Create Virtual Copy") { library.createCopy() }.keyboardShortcut("'").disabled(!library.canVersion)
            Button(library.active?.virtualCopy == nil ? "Remove Photo from Catalogue…" : "Remove Virtual Copy…") {
                library.askToRemove()
            }.disabled(!library.canVersion)
        }
        Button("Open Project…") { projects.choose(create: false) }.keyboardShortcut("o")
        Menu("Open Recent") {
            ForEach(projects.list.records.filter { $0.id != projects.current }) { record in
                Button(record.name) { projects.open(record) }.help(record.file.path)
            }
        }.disabled(projects.list.records.allSatisfy { $0.id == projects.current })
        Divider()
        Button("Back Up Catalogue…") { projects.backup() }.disabled(projects.library == nil)
        Button("Restore Catalogue…") { projects.restore() }
        Divider()
        if let library = projects.library {
            Button("Track Folder…") { library.chooseTrackedFolder() }
            Button(library.checkingOriginals ? "Stop Checking Originals" : "Check Originals") {
                if library.checkingOriginals { library.monitor?.cancel() }
                else { library.monitor?.request(verifyAll: true) }
            }.disabled(library.photos.isEmpty)
        }
        Button("Find Exported Edit…") { projects.library?.chooseExport() }
            .disabled(projects.library?.toolOpen != false)
        Button("Locate Original…") {
            if let library = projects.library, let photo = library.active { library.locateOriginal(photo) }
        }.disabled(projects.library?.current == nil)
        Button("Find Originals…") { projects.library?.sheet = .findOriginals }
            .disabled(projects.library?.selected.isEmpty != false)
        Button("Export Catalogue Metadata…") { projects.exportMetadata() }
            .disabled(projects.library?.photos.isEmpty != false)
    }
}

// Local viewing preferences only. A photo key distinguishes virtual copies,
// the digest distinguishes an original from a new file at the same path.
struct ProjectPosition: Codable {
    static func read(_ catalogue: Catalogue) -> Self? {
        guard catalogue.upgrade == nil, let key = catalogue.positionKey,
              let data = UserDefaults.standard.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(Self.self, from: data)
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
}

extension Library {
    func savePosition() {
        guard let key = catalogue.positionKey else { return }
        let index = visibleIndex(current)
        let position = ProjectPosition(scope: scope, includeSubfolders: includeSubfolders, filter: filter,
                                       ordering: ordering, photo: current, digest: active?.digest,
                                       develop: develop, index: index ?? 0, next: neighbor(1)?.id,
                                       previous: neighbor(-1)?.id, scroll: gridPosition)
        if let data = try? JSONEncoder().encode(position) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }
}
