import Foundation
import Grain
import GrainZig

extension Library {
    func trackedFolder(at path: String) -> URL? {
        trackedFolders.first { $0.path.utf8.elementsEqual(path.utf8) }
    }

    func trackFolder(_ url: URL) {
        guard canUpdateOriginals, url.isFileURL else { return }
        run { [self] in
            status = "Checking folder…"
            let root = try await Self.checkedFolder(url)
            try Task.checkCancellation()
            status = "Ready"
            includeTrackedFolder(root)
        }
    }

    func trackingIncludes(_ root: URL) -> Bool {
        trackedFolders.contains { $0.path.utf8.elementsEqual(root.path.utf8) || sg_folder_contains($0.path, root.path) }
    }

    func includeTrackedFolder(_ root: URL) {
        if trackedFolder(at: root.path) != nil { scanFolders(); return }
        setTrackedFolders(trackedFolders + [root])
    }

    @concurrent static func checkedFolder(_ url: URL) async throws -> URL {
        let root = url.standardizedFileURL.resolvingSymlinksInPath()
        let info = try? root.resourceValues(forKeys: [.isDirectoryKey, .volumeIsLocalKey])
        guard info?.isDirectory == true, info?.volumeIsLocal == true, root.path != "/",
              root.path != URL.homeDirectory.resolvingSymlinksInPath().path else {
            throw Failure("Choose a local photo folder inside this location.")
        }
        return root
    }

    func stopTracking(_ root: URL) {
        guard canUpdateOriginals else { return }
        setTrackedFolders(trackedFolders.filter { $0 != root })
    }

    private func setTrackedFolders(_ roots: [URL]) {
        do {
            try catalogue.saves.submit("the tracked folders") { try $0.saveTrackedFolders(roots) }
            trackedFolders = roots
            newPhotos = []
            possibleMoves = []
            offlineFolders = []
            // The monitor knows which originals it has read. A new one would read them all again.
            guard let monitor else { startMonitoring(); return }
            monitor.cancelDiscovery()
            monitor.watchFolders()
            monitor.requestDiscovery()
        } catch { self.error = error.localizedDescription }
    }

    func scanFolders() { monitor?.requestDiscovery() }
    func stopFolderScan() { monitor?.cancelDiscovery() }

    func reviewNewPhotos() {
        guard canUpdateOriginals, !scanningFolders, !newPhotos.isEmpty else { return }
        reviewAdditions = newPhotos
        sheet = .ingest
    }

    func locateFolder(_ root: URL) {
        guard canUpdateOriginals, !scanningFolders, trackedFolders.contains(root) else { return }
        locatingFolder = root
        sheet = .findOriginals
    }

    func relocateFolder(_ review: FolderRelocation, selected: [FolderMatch]) {
        run { [self] in
            status = "Verifying folder…"
            let result = try await catalogue.relocateFolder(review, selected: selected)
            trackedFolders = result.folders
            applyRelinks(result.families)
            status = "Tracking \(review.destination.lastPathComponent) · Reconnected \(result.families.count)"
        }
    }

    func reviewMoves() {
        guard canUpdateOriginals, !scanningFolders, !possibleMoves.isEmpty else { return }
        reviewingMoves = true
        sheet = .findOriginals
    }
}
