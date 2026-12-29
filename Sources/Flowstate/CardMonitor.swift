import SwiftUI
import Grain

struct CardMonitor: ViewModifier {
    let lib: Library
    /// Another screen is in front of the photos.
    var hidden = false
    @ViewState private var offers = [URL]()
    @ViewState private var mounted = Set<URL>()

    // A card can return before the cancelled job or its notice has gone away.
    private func resumeImport() {
        while lib.canUpdateOriginals, let volume = mounted.popFirst() { lib.resumeAdding(from: volume) }
    }
    // The same mount path may now belong to a different drive. Discard
    // pending reviews and cached file stamps, but keep the watch itself.
    private func refreshFolders(on volume: URL) {
        lib.importDraft?.mounts += 1
        if lib.trackedFolders.contains(where: { $0.pathComponents.starts(with: volume.pathComponents) }) {
            // An open review lists files that a new check has yet to see.
            if lib.importDraft?.reviewing == true || !lib.reviewAdditions.isEmpty {
                lib.discardImport()
                lib.status = "A tracked drive changed. Review new photos again."
            }
            lib.startMonitoring()
        } else {
            lib.monitor?.watchFolders()
            lib.monitor?.request()
        }
    }

    @ViewState private var probes = [URL: Task<Void, Never>]()
    private let notifications = NSWorkspace.shared.notificationCenter

    func body(content: Content) -> some View {
        content
            .safeAreaInset(edge: .top, spacing: 0) {
                if let card = offers.first, !lib.presenting, !hidden {
                    HStack(spacing: 12) {
                        Label("Camera card connected", systemImage: "sdcard")
                        Text(card.lastPathComponent).foregroundStyle(Color.quietInk).lineLimit(1)
                        Spacer()
                        Button("Dismiss") { offers.removeAll { $0 == card } }
                        Button("Import photos…") {
                            offers.removeAll { $0 == card }
                            lib.offeredCard = card
                            lib.sheet = .ingest
                        }.disabled(lib.job != nil).buttonStyle(StudioButtonStyle(primary: true))
                    }.buttonStyle(StudioButtonStyle()).font(.system(size: 12)).padding(.horizontal, Style.edge).frame(height: 36).background(Color.panel)
                }
            }
            .onAppear { lib.startMonitoring() }
            .onDisappear {
                for task in probes.values { task.cancel() }
                probes.removeAll()
                mounted.removeAll()
                lib.stopMonitoring()
            }
            .onChange(of: lib.canUpdateOriginals) { resumeImport(); lib.monitor?.resume() }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                lib.monitor?.request()
            }
            .onReceive(notifications.publisher(for: NSWorkspace.didMountNotification)) { event in
                guard let volume = event.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL else { return }
                refreshFolders(on: volume)
                mounted.insert(volume)
                resumeImport()
                probes[volume]?.cancel()
                probes[volume] = Task {
                    let card = await CardImport.mountedCard(volume)
                    guard !Task.isCancelled else { return }
                    probes[volume] = nil
                    guard let card, !offers.contains(card), !lib.importCards.contains(card) else { return }
                    offers.append(card)
                }
            }
            .onReceive(notifications.publisher(for: NSWorkspace.didRenameVolumeNotification)) { event in
                guard let old = event.userInfo?[NSWorkspace.volumeOldURLUserInfoKey] as? URL,
                      let volume = event.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL else { return }
                Task { await PhotoBudget.renamed(old, to: volume) }
            }
            .onReceive(notifications.publisher(for: NSWorkspace.didUnmountNotification)) { event in
                guard let volume = event.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL else { return }
                Task { await PhotoBudget.unmounted(volume) }
                refreshFolders(on: volume)
                probes.removeValue(forKey: volume)?.cancel()
                func removed(_ card: URL) -> Bool { card.path.utf8.elementsEqual(volume.path.utf8) }
                mounted.remove(volume)
                offers.removeAll(where: removed)
                guard lib.importCards.contains(where: removed) || lib.offeredCard.map(removed) == true else {
                    if let draft = lib.importDraft, draft.roots.contains(where: { $0.pathComponents.starts(with: volume.pathComponents) }) {
                        draft.disconnected()
                    }
                    return
                }
                let notice = ImportReceipt.disconnected(volume, lib.incoming?.added)
                let importing = lib.job != nil && lib.unfinished?.importing == true
                let inUse = importing || lib.sheet == .ingest
                if importing { lib.stopJob() }
                lib.discardImport()
                lib.importCards.removeAll()
                guard inUse else { return }
                // The import may have just finished and reported its failed photos.
                lib.error = [notice, lib.error].compactMap { $0 }.joined(separator: "\n")
            }
            .onChange(of: lib.importCards) { offers.removeAll(where: lib.importCards.contains) }
            .onChange(of: lib.job == nil) {
                if lib.job == nil, lib.importDraft == nil { lib.importCards.removeAll() }
            }
    }
}
