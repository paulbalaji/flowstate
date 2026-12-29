import Foundation
import Grain

extension Library {
    var canUpdateOriginals: Bool { !closed && job == nil && !presenting && draft == nil }

    func startMonitoring(receipts: OriginalAudit.Receipts = [:]) {
        guard !closed else { return }
        // A second Add can replace a monitor that hasn't published the first one yet.
        var receipts = receipts
        if !receipts.isEmpty, let earlier = monitor?.receipts, !earlier.isEmpty {
            receipts.merge(earlier) { latest, _ in latest }
        }
        stopMonitoring()
        newPhotos = []
        possibleMoves = []
        offlineFolders = []
        guard !photos.isEmpty || !trackedFolders.isEmpty else { return }
        monitor = OriginalMonitor(self, receipts: receipts)
        monitor?.request()
        readOrientations()
    }

    func stopMonitoring() {
        monitor?.stop()
        monitor = nil
        orientations.stop()
    }
}

@MainActor final class OriginalMonitor {
    /// How long a file has to stay the same before it counts as complete.
    static var settling = Duration.seconds(2)
    private weak var library: Library?
    private let audit: OriginalAudit
    private(set) var receipts: OriginalAudit.Receipts
    let discovery: FolderDiscovery
    private var folderTask: Task<Void, Never>?
    private var pendingDiscovery = false
    private let events = FolderEvents()
    private var watch: Task<Void, Never>?
    private var baseline: NSObjectProtocol?
    private var orientation: NSObjectProtocol?
    private var colour: NSObjectProtocol?
    private var task: Task<Void, Never>?
    private var pending = false
    private var force = false

    init(_ library: Library, receipts: OriginalAudit.Receipts) {
        self.library = library
        self.receipts = receipts
        discovery = FolderDiscovery(excluding: library.catalogue.previews)
        audit = OriginalAudit(cache: library.catalogue.previews, project: library.catalogue.file, receipts: receipts)
        colour = NotificationCenter.default.addObserver(forName: OriginalAudit.PhoneColour.verified, object: nil, queue: nil) { [weak self] note in
            guard let update = note.object as? OriginalAudit.PhoneColour else { return }
            Task { @MainActor in
                guard let library = self?.library, library.monitor === self else { return }
                do { try library.applyPhoneColour(update) }
                catch { library.error = error.localizedDescription }
            }
        }
        orientation = NotificationCenter.default.addObserver(forName: OriginalAudit.Orientation.verified, object: nil, queue: nil) { [weak self] note in
            guard let update = note.object as? OriginalAudit.Orientation else { return }
            Task { @MainActor in
                guard let library = self?.library, library.monitor === self else { return }
                do { try library.applyOrientation(update) }
                catch { library.error = error.localizedDescription }
            }
        }
        baseline = NotificationCenter.default.addObserver(forName: OriginalAudit.baseline, object: nil, queue: nil) { [weak self] note in
            guard let update = note.object as? OriginalAudit.Update else { return }
            Task { @MainActor in
                guard let library = self?.library, library.monitor === self,
                      let photo = library.photos.first(where: { $0.url == update.url }),
                      photo.digest == update.old, photo.dngDigest == nil else { return }
                do { _ = try library.applyDNGUpdates([update.url: update]) }
                catch { library.error = error.localizedDescription }
            }
        }
        watchFolders()
    }

    func watchFolders() {
        guard let library else { return }
        let folders = library.originalFolders
        watch?.cancel()
        watch = Task { [weak self, events, trees = library.trackedFolders] in
            await events.watch(folders: folders, trees: trees) { [weak self] in self?.request() }
        }
    }

    func stop() {
        if let baseline { NotificationCenter.default.removeObserver(baseline) }
        if let colour { NotificationCenter.default.removeObserver(colour) }
        if let orientation { NotificationCenter.default.removeObserver(orientation) }
        watch?.cancel()
        Task { [events] in await events.stop() }
        cancelDiscovery()
        cancel()
        library = nil
    }

    func cancel() {
        task?.cancel()
        task = nil
        pending = false
        force = false
        library?.checkingOriginals = false
    }

    // A burst of writes during a long audit needs just one follow-up pass.
    func request(verifyAll: Bool = false) {
        if !verifyAll { pendingDiscovery = true }
        pending = library?.photos.isEmpty == false
        force = force || verifyAll
        resume()
    }

    func requestDiscovery() {
        pendingDiscovery = true
        resumeDiscovery()
    }

    func cancelDiscovery() {
        folderTask?.cancel()
        folderTask = nil
        pendingDiscovery = false
        library?.scanningFolders = false
    }

    private func resumeDiscovery() {
        guard pendingDiscovery, folderTask == nil, let library, !library.trackedFolders.isEmpty,
              library.canUpdateOriginals else { return }
        pendingDiscovery = false
        library.scanningFolders = true
        let removed = (try? library.catalogue.removedOriginals()) ?? []
        folderTask = Task(priority: .utility) { [weak self, roots = library.trackedFolders, photos = library.photos, discovery] in
            defer {
                if !Task.isCancelled, let self {
                    folderTask = nil
                    self.library?.scanningFolders = false
                    resumeDiscovery()
                }
            }
            do {
                while !Task.isCancelled {
                    let changes = try await discovery.scan(roots: roots, photos: photos, removed: removed)
                    guard !Task.isCancelled, let self, let library = self.library else { return }
                    guard library.canUpdateOriginals else { pendingDiscovery = true; return }
                    library.newPhotos = changes.additions
                    library.possibleMoves = changes.possibleMoves
                    library.offlineFolders = changes.offline
                    if !changes.settling { return }
                    // The final write may already have fired its only notification.
                    try await Task.sleep(for: Self.settling)
                    guard library.canUpdateOriginals else { pendingDiscovery = true; return }
                    pendingDiscovery = false
                }
            } catch {
                if !Task.isCancelled { self?.library?.status = error.localizedDescription }
            }
        }
    }

    func resume() {
        resumeDiscovery()
        guard pending, task == nil, let library else { return }
        // The review can fill in while the update notice is on screen.
        // Other catalogue work waits until it has been dismissed.
        if library.upgrade != nil {
            task = Task(priority: .utility) { [weak self, weak library] in
                do { try await library?.resolveShadows() }
                catch { if !Task.isCancelled { library?.error = error.localizedDescription } }
                guard let self, !Task.isCancelled else { return }
                task = nil
                if library?.upgrade == nil { resume() }
            }
            return
        }
        guard library.canUpdateOriginals else { return }
        pending = false
        let verifyAll = force
        force = false
        library.checkingOriginals = true
        task = Task(priority: .utility) { [weak self, photos = library.photos, audit] in
            do {
                let (issues, updates) = try await audit.review(photos, verifyAll: verifyAll) { [weak self] early in
                    guard !Task.isCancelled, let library = self?.library, library.canUpdateOriginals else { return }
                    library.showOriginalIssues(library.originalIssues.merging(early) { _, new in new }, complete: false)
                }
                guard !Task.isCancelled, let self, let library = self.library else { return }
                receipts.removeAll()
                if library.canUpdateOriginals {
                    let changed = try library.applyDNGUpdates(updates)
                    library.showOriginalIssues(issues)
                    try await library.resolveBalances()
                    try await library.resolveShadows()
                    if changed {
                        library.status = "Metadata changed outside flowstate. Your edits are unchanged."
                    } else if verifyAll {
                        library.status = "Last check · " + (issues.isEmpty ? "All originals verified" : "\(issues.count) unavailable")
                    }
                } else {
                    pending = true
                }
                task = nil
                library.checkingOriginals = false
                resume()
            } catch {
                guard !(error is CancellationError), let self, let library = self.library else { return }
                task = nil
                library.checkingOriginals = false
                library.error = error.localizedDescription
            }
        }
    }
}
