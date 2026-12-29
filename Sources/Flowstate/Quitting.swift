import AppKit

/// What quitting now would cut short.
struct UnfinishedWork {
    var importing = false
    var left: Int
    let total: Int

    @MainActor var question: NSAlert {
        let alert = NSAlert()
        alert.messageText = importing ? "Quit while importing?" : "Quit while exporting?"
        let photos = left == total ? photoCountLabel(total) : "\(left) of \(photoCountLabel(total))"
        alert.informativeText = photos + (left == 1 ? " hasn’t been " : " haven’t been ") + (importing ? "imported yet." : "exported yet.")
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
    /// A drive that no longer responds must not hold up Shut Down.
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
        guard let job = library.job, let work = library.unfinished, work.left > 0 else {
            defer { pending = nil }
            return save(library) ? .terminateNow : .terminateCancel
        }
        if !job.isCancelled, !ask(work.question) {
            pending = nil
            reopen()
            return .terminateCancel
        }
        // Whoever is writing a file finishes or removes it before the job ends.
        job.cancel()
        Task { await job.value; finish(request) }
        Task { try? await Task.sleep(for: limit); finish(request) }
        return .terminateLater
    }

    private func save(_ library: Library) -> Bool {
        if library.keepEverything() { return true }
        let question = NSAlert()
        question.messageText = "Couldn’t save the project"
        question.informativeText = "Reconnect the drive, check free space and write permissions, or close any other copy of the project. Then try again. If you quit now, you’ll lose your unsaved edits."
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
        guard pending == request else { return }
        let saved = projects?.library.map { save($0) } ?? true
        pending = nil
        end(saved)
    }
}
