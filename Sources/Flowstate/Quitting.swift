import AppKit
import Grain

/// What quitting now would cut short.
struct UnfinishedWork {
    enum Kind: String { case importing, exporting, merging }

    var kind = Kind.exporting
    var left: Int
    let total: PhotoCount

    @MainActor var question: NSAlert {
        let alert = NSAlert()
        let importing = kind == .importing
        if kind == .merging {
            alert.messageText = "Quit while merging?"
            alert.informativeText = "The new photo isn’t finished yet."
            alert.addButton(withTitle: "Keep Merging")
            alert.addButton(withTitle: "Quit")
            return alert
        }
        alert.messageText = importing ? "Quit while importing?" : "Quit while exporting?"
        // A job can stop between the RAW and its JPEG. Progress is per file then.
        let unit = total.pairs == 0 ? total.short : PhotoCount.fileLabel(total.files)
        if left == total.files && total.pairs > 0 {
            alert.informativeText = total.label + (importing ? " still to import." : " still to export.")
        } else {
            let photos = left == total.files ? total.short : "\(left.formatted()) of " + unit
            alert.informativeText = photos + (left == 1 ? " hasn’t been " : " haven’t been ") + (importing ? "imported yet." : "exported yet.")
        }
        alert.addButton(withTitle: importing ? "Keep Importing" : "Keep Exporting")
        alert.addButton(withTitle: "Quit")
        return alert
    }
}

/// Quit, Log Out, Restart and Shut Down can still be cancelled here.
@MainActor final class Quitting: NSObject, NSApplicationDelegate {
    weak var projects: Projects?
    /// The window may already be closed. An export that goes on needs it back.
    var reopen: @MainActor () -> Void = {}
    var ask: @MainActor (NSAlert) -> Bool = { alert in
        NSApp.activate(ignoringOtherApps: true)
        return alert.runModal() == .alertSecondButtonReturn
    }
    var end: @MainActor (Bool) -> Void = { NSApp.reply(toApplicationShouldTerminate: $0) }
    /// Count only awake time while waiting for a drive that no longer responds.
    var limit = Duration.seconds(10)
    private var pending: UUID?

    private var launched = false, restored = false

    func applicationWillFinishLaunching(_ notification: Notification) {
        NotificationCenter.default.addObserver(self, selector: #selector(windowsRestored), name: NSApplication.didFinishRestoringWindowsNotification, object: nil)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        launched = true
        openWindow()
    }

    // On a busy Mac this comes after the launch.
    @objc private func windowsRestored() {
        restored = true
        openWindow()
    }

    /// macOS can remember that the window was closed and start the app without one.
    private func openWindow() {
        guard launched, restored else { return }
        DispatchQueue.main.async { [self] in
            // A minimised or hidden window is there too, and stays as it is.
            if !NSApp.windows.contains(where: { $0.styleMask.contains(.titled) }) { reopen() }
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard pending == nil else { return .terminateCancel }
        guard let library = projects?.library else { return .terminateNow }
        let request = UUID()
        pending = request
        // Either question can take the mouse release, even if the user keeps the project open.
        library.releaseDrag()
        library.masks.stopPicking()
        guard let job = library.job, let work = library.unfinished, work.left > 0 else {
            return save(library, request)
        }
        if !job.isCancelled, !ask(work.question) {
            pending = nil
            reopen()
            return .terminateCancel
        }
        // Whoever is writing a file finishes or removes it before the job ends.
        job.cancel()
        Task { await job.value; finish(request) }
        Task { try? await Task.sleep(for: limit, clock: .suspending); finish(request) }
        return .terminateLater
    }

    private var draining = false

    private func save(_ library: Library, _ request: UUID) -> NSApplication.TerminateReply {
        guard library.saveFailure == nil, library.keepEverything() else {
            defer { pending = nil }
            return confirmLoss(library) ? .terminateNow : .terminateCancel
        }
        let saves = library.project.saves
        guard saves.running else { pending = nil; return .terminateNow }
        draining = true
        let sealed = saves.sealed
        saves.sealed = true
        func reply(_ completed: Bool) {
            guard pending == request else { return }
            let quit = completed && library.saveFailure == nil || confirmLoss(library)
            saves.sealed = sealed
            draining = false
            pending = nil
            end(quit)
        }
        Task { try? await saves.drain(); reply(true) }
        Task { try? await Task.sleep(for: limit, clock: .suspending); reply(false) }
        return .terminateLater
    }

    private func confirmLoss(_ library: Library) -> Bool {
        let question = NSAlert()
        question.messageText = "Couldn’t save the project"
        let reason = library.error ?? "Saving hasn’t finished. Check the project drive and try again."
        question.informativeText = reason + " If you quit now, you’ll lose your unsaved edits."
        question.addButton(withTitle: "Keep Open").keyEquivalent = "\r"
        question.addButton(withTitle: "Quit Without Saving").hasDestructiveAction = true
        // The alert takes the place of the save error. A released control still needs its retry button.
        if !library.canRetryGesture { library.error = nil }
        if ask(question) { return true }
        reopen()
        return false
    }

    private func finish(_ request: UUID) {
        // A cancelled quit can leave the earlier timeout running during a later request.
        guard pending == request, !draining else { return }
        guard let library = projects?.library else { pending = nil; end(true); return }
        let result = save(library, request)
        if result != .terminateLater { end(result == .terminateNow) }
    }
}
