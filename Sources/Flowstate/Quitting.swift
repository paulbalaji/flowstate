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

/// Quit, Log Out and Shut Down come here first. Edits are saved after this, once macOS says that the app will end.
@MainActor final class Quitting: NSObject, NSApplicationDelegate {
    weak var projects: Projects?
    /// The window may already be closed. An export that goes on needs it back.
    var reopen: @MainActor () -> Void = {}
    var ask: @MainActor (NSAlert) -> Bool = { alert in
        NSApp.activate(ignoringOtherApps: true)
        return alert.runModal() == .alertSecondButtonReturn
    }
    var end: @MainActor () -> Void = { NSApp.reply(toApplicationShouldTerminate: true) }
    /// A drive that no longer responds must not hold up Shut Down.
    var limit = Duration.seconds(10)
    private var busy = false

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
        guard !busy else { return .terminateCancel }
        guard let library = projects?.library, let job = library.job, let work = library.unfinished, work.left > 0 else { return .terminateNow }
        busy = true
        if !job.isCancelled, !ask(work.question) {
            busy = false
            reopen()
            return .terminateCancel
        }
        // Whoever is writing a file finishes or removes it before the job ends.
        job.cancel()
        Task { await job.value; finish() }
        Task { try? await Task.sleep(for: limit); finish() }
        return .terminateLater
    }

    private func finish() {
        guard busy else { return }
        busy = false
        end()
    }
}
