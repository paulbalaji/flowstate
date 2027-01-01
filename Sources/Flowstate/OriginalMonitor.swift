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
    private var task: Task<Void, Never>?
    private var pending = false
    private var force = false

    init(_ library: Library, receipts: OriginalAudit.Receipts) {
        self.library = library
        self.receipts = receipts
        discovery = FolderDiscovery(excluding: library.project.previews)
        audit = OriginalAudit(cache: library.project.previews, project: library.project.file, receipts: receipts)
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
                do { _ = try await library.applyDNGUpdates([update.url: update]) }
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
        folderTask = Task(priority: .utility) { [weak self, roots = library.trackedFolders, photos = library.photos, discovery, watch] in
            defer {
                if !Task.isCancelled, let self {
                    folderTask = nil
                    self.library?.scanningFolders = false
                    resumeDiscovery()
                }
            }
            do {
                // FSEvents starts at the current event. A file arriving after the first
                // scan but before the watch starts would be missed by both.
                await watch?.value
                try Task.checkCancellation()
                let removed = try await library.project.saves.perform { try $0.removedOriginals() }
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
        guard pending, task == nil, let library, library.canUpdateOriginals else { return }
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
                    var issues = issues
                    for url in Set(library.photos.filter { $0.updating != nil }.map(\.url)) where issues[url] != .offline {
                        try? await library.settleUpdate(url)
                        if !library.photos.contains(where: { $0.url == url && $0.updating != nil }) { issues[url] = nil }
                    }
                    let changed = try await library.applyDNGUpdates(updates)
                    library.showOriginalIssues(issues)
                    try await library.resolveBalances()
                    if changed {
                        library.status = "Metadata changed outside flowstate. Your edits are unchanged."
                    } else if verifyAll {
                        library.status = "Last check · " + (issues.isEmpty ? "All originals verified" : "\(issues.count.formatted()) unavailable")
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
