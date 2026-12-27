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
    private(set) var startupError: String?
    private var loader: Task<Void, Never>?
    private var loadingFile: URL?
    var opening: Bool { loader != nil }
    private var launchProject: URL?
    var busy: Bool { opening || library?.job != nil || library?.presenting == true || library?.drafting == true }
    var current: URL? { library?.catalogue.projectURL }
    var title: String { current?.deletingPathExtension().lastPathComponent ?? "Default catalogue" }
    var recent: [URL] {
        NSDocumentController.shared.recentDocumentURLs.filter {
            $0.pathExtension.lowercased() == "flowstate" && $0 != current
        }
    }

    init(library: Library? = nil) {
        if let library { self.library = library }
        else { open(nil) }
        // Closing the window ends the app too.
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: nil) { [weak self] _ in
            MainActor.assumeIsolated {
                // A number typed without Return counts too, even if another app is in front.
                if let entry = self?.library?.keyboard.entry { entry.window?.makeFirstResponder(nil) }
                _ = self?.library?.keepTool()
            }
        }
    }

    // The background task owns the connection until the backup and upgrade
    // are complete. Only the main actor uses it after the handover.
    @concurrent private static func prepare(_ file: URL?, root: URL, create: Bool) async throws -> sending (Catalogue, [Photo], [URL], [SavedFilter], Library.InitialIndex) {
        let db: Catalogue
        if let file {
            let path = create ? file : file.standardizedFileURL.resolvingSymlinksInPath()
            try Task.checkCancellation()
            db = try Catalogue.project(path, cache: root, create: create)
        } else { db = try Catalogue(at: root) }
        try Task.checkCancellation()
        let photos = try db.loadUpdated()
        try Task.checkCancellation()
        return try (db, photos, db.trackedFolders(), db.savedFilters(), Library.InitialIndex(db, photos))
    }

    func stopOpening() {
        guard let loader else { return }
        loader.cancel()
        self.loader = nil
        launchProject = nil
        let message = "The drive isn’t responding. The state of \(loadingFile?.lastPathComponent ?? "the catalogue") is unknown."
        if let library { library.status = message }
        else { startupError = message }
    }

    func open(_ url: URL?, create: Bool = false, restoring backup: URL? = nil) {
        // Finder can deliver a project while the default catalogue is opening.
        if opening, library == nil, let url, !create { launchProject = url; return }
        guard !busy else {
            library?.error = "Finish the current operation before switching projects."
            return
        }
        // Before reading, in case it is the same project again.
        if let library, !library.keepTool() { return }
        loadingFile = url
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
                if let backup, let url { try await Catalogue.restore(from: backup, to: url) }
                try Task.checkCancellation()
                let (db, photos, folders, filters, index) = try await Self.prepare(url, root: root, create: create)
                try Task.checkCancellation()
                let next = Library(catalogue: db, loaded: photos, folders: folders, filters: filters, prepared: index)
                library?.clearUndo()
                library?.savePosition()
                library?.stopMonitoring()
                library?.heldPanel = nil
                library = next
                if let file = db.projectURL { NSDocumentController.shared.noteNewRecentDocumentURL(file) }
            } catch {
                guard !Task.isCancelled else { return }
                if let library { library.error = error.localizedDescription }
                else { startupError = error.localizedDescription }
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
            ForEach(projects.recent, id: \.self) { file in
                Button(file.deletingPathExtension().lastPathComponent + "  ·  " + file.deletingLastPathComponent().lastPathComponent) {
                    projects.open(file)
                }.help(file.path)
            }
        }.disabled(projects.recent.isEmpty)
        Button("Return to Default Catalogue") { projects.open(nil) }.disabled(projects.current == nil)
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
    let targetCollection: String?
}

extension Library {
    func savePosition() {
        guard let key = catalogue.positionKey else { return }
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
