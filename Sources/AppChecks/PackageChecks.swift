import AppKit
import CryptoKit
@testable import Flowstate
import Grain

/// What only the package can show. It starts like the app that people download, in the background and with a home of its own.
@MainActor func checkPackage(_ app: URL, _ root: URL) throws {
    guard let bundle = Bundle(url: app), let info = bundle.infoDictionary, let executable = bundle.executableURL else { throw Failure("No app at \(app.path)") }
    guard bundle.bundleIdentifier == "com.paulbalaji.flowstate" else { throw Failure("The app is called \(bundle.bundleIdentifier ?? "nothing")") }
    guard let version = info["CFBundleShortVersionString"] as? String, version.wholeMatch(of: /\d+\.\d+\.\d+/) != nil else { throw Failure("The app has no version") }
    let exported = (info["UTExportedTypeDeclarations"] as? [[String: Any]])?.first
    let tags = exported?["UTTypeTagSpecification"] as? [String: Any]
    let opened = (info["CFBundleDocumentTypes"] as? [[String: Any]])?.first?["LSItemContentTypes"] as? [String]
    guard exported?["UTTypeIdentifier"] as? String == "com.paulbalaji.flowstate.project", opened == ["com.paulbalaji.flowstate.project"],
          tags?["public.filename-extension"] as? [String] == ["flowstate"] else { throw Failure("The app does not open .flowstate projects") }
    for (name, kind) in [("wordmark", "svg"), ("howe-ridge", "jpg"), ("flowstate", "icns")] {
        guard let picture = bundle.url(forResource: name, withExtension: kind).flatMap(NSImage.init(contentsOf:)), picture.isValid else {
            throw Failure("The app has no \(name).\(kind)")
        }
    }
    for name in ["LICENSE", "jpegli-LICENSE.txt", "opencv-LICENSE.txt", "rawtoaces-LICENSE.txt"] {
        guard let file = bundle.url(forResource: name, withExtension: nil), try !Data(contentsOf: file).isEmpty else {
            throw Failure("The app has no \(name)")
        }
    }
    for name in ["SPEKTRAFILM_LICENSE.txt", "CREDITS.txt", "CHANGELOG.txt"] {
        guard let file = bundle.url(forResource: name, withExtension: nil, subdirectory: "films"),
              try !Data(contentsOf: file).isEmpty else { throw Failure("Missing film notice \(name)") }
    }
    let signature = Process()
    signature.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
    signature.arguments = ["--verify", "--strict", app.path]
    try signature.run()
    signature.waitUntilExit()
    guard signature.terminationStatus == 0 else { throw Failure("The signature does not match the app") }
    // Scripts/host.sh notes which app it built these checks with. Those of another build would pass an app they never saw.
    let noted = try? String(contentsOf: Bundle.main.executableURL!.deletingLastPathComponent().appending(path: "AppChecks.app-sha256"), encoding: .utf8)
    let sum = SHA256.hash(data: try Data(contentsOf: executable)).map { String(format: "%02x", $0) }.joined()
    guard noted?.trimmingCharacters(in: .whitespacesAndNewlines) == sum else { throw Failure("These checks were built with another app") }

    func saved() -> NSDictionary {
        CFPreferencesCopyMultiple(nil, "com.paulbalaji.flowstate" as CFString, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
    }
    let before = saved(), home = root.appending(path: "Package")
    let running = Process(), output = home.appendingPathExtension("txt")
    try Data().write(to: output)
    running.executableURL = executable
    running.environment = ProcessInfo.processInfo.environment.merging(["FLOWSTATE_HOME": home.path, "FLOWSTATE_BACKGROUND": "1"]) { $1 }
    running.standardOutput = try FileHandle(forWritingTo: output)
    running.standardError = FileHandle.nullDevice
    func said() -> String { (try? String(contentsOf: output, encoding: .utf8)) ?? "" }
    // An old script must not open the user's project instead of checking something.
    let old = Process()
    old.executableURL = executable
    old.arguments = ["--check-workspace"]
    old.environment = running.environment
    old.standardOutput = FileHandle.nullDevice
    old.standardError = FileHandle.nullDevice
    try old.run()
    defer { if old.isRunning { old.terminate(); old.waitUntilExit() } }
    try waitFor("The app opens with --check-workspace") { !old.isRunning }
    guard old.terminationStatus == 2, !FileManager.default.fileExists(atPath: home.path) else { throw Failure("The app accepts --check-workspace") }
    let project = try Project.fixture(at: home)
    try project.save([workspacePhoto(root.appending(path: "package.jpg"), bytes: Data([1]))])
    var list = ProjectList(home: home)
    _ = list.opened(project.file, identity: ProjectIdentity(at: project.file), bookmark: nil)
    /// Without its name or content, which would need a permission.
    func window() -> Bool {
        let all = CGWindowListCopyWindowInfo(.optionAll, kCGNullWindowID) as? [[String: Any]] ?? []
        return all.contains {
            let size = $0[kCGWindowBounds as String] as? [String: Double]
            return $0[kCGWindowOwnerPID as String] as? Int32 == running.processIdentifier && size?["Width"] ?? 0 >= WorkspaceLayout.minimum.width
        }
    }
    try running.run()
    defer { if running.isRunning { running.terminate(); running.waitUntilExit() } }
    try waitFor("The app has no window") {
        guard running.isRunning else { throw Failure("The app ended with \(running.terminationStatus). \(said())") }
        return window()
    }
    try waitFor("The app does not open the last project") { ProjectList(home: home).records.first?.summary?.photos == 1 }
    guard NSWorkspace.shared.frontmostApplication?.processIdentifier != running.processIdentifier else { throw Failure("The app came to the front") }
    let name = checkIdentifier(running.processIdentifier)
    guard CFPreferencesCopyAppValue("testRun" as CFString, name as CFString) as? String == name else {
        throw Failure("The app does not use its own settings")
    }
    // Quit as in the menu, so that everything it does on the way out happens.
    guard let quitting = NSRunningApplication(processIdentifier: running.processIdentifier), quitting.terminate() else { throw Failure("The app cannot be asked to quit") }
    try waitFor("The app does not quit") { !running.isRunning }
    guard running.terminationReason == .exit, running.terminationStatus == 0, said().isEmpty else {
        throw Failure("The app ended with \(running.terminationStatus). \(said())")
    }
    guard saved() == before else { throw Failure("The app changed the user's settings") }
}

/// Starts the app in a process of its own, which changes its window and quits.
let windowCheck = "--check-window"
private let closeStep = "close", minimisedStep = "expect it minimised"
/// Where 0.7.0 left its window.
private let earlierFrame = CGRect(x: 60, y: 90, width: 960, height: 620)
private let windowIdentifier = "com.paulbalaji.flowstate.windowcheck"

@MainActor func checkReopening(_ root: URL) throws -> Bool {
    // macOS keeps the windows and settings of an app by its identifier. This one is never the user's app.
    let bundle = root.appending(path: "Window.app")
    let folder = bundle.appending(path: "Contents/MacOS"), executable = folder.appending(path: "AppChecks")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try FileManager.default.copyItem(at: Bundle.main.executableURL!, to: executable)
    try (["CFBundleIdentifier": windowIdentifier, "CFBundleExecutable": "AppChecks", "CFBundlePackageType": "APPL"] as NSDictionary)
        .write(to: bundle.appending(path: "Contents/Info.plist"))
    let signing = try Process.run(URL(fileURLWithPath: "/usr/bin/codesign"), arguments: ["--force", "--sign", "-", bundle.path])
    signing.waitUntilExit()
    guard signing.terminationStatus == 0 else { throw Failure("Cannot sign the app that closes its window") }
    let home = root.appending(path: "Window"), output = root.appending(path: "Window.txt")
    var starts = [String]()
    func start(_ step: String) throws {
        starts.append(step)
        let app = Process()
        try Data().write(to: output)
        app.executableURL = executable
        app.arguments = [windowCheck, step]
        app.environment = ProcessInfo.processInfo.environment.merging(["FLOWSTATE_HOME": home.path, "FLOWSTATE_BACKGROUND": "1"]) { $1 }
        app.standardOutput = try FileHandle(forWritingTo: output)
        try app.run()
        defer { if app.isRunning { app.terminate(); app.waitUntilExit() } }
        try waitFor("Start \(starts.count) of \(starts) did not quit") { !app.isRunning }
        guard app.terminationStatus == 0 else {
            throw Failure("Start \(starts.count) of \(starts): " + (try String(contentsOf: output, encoding: .utf8)))
        }
    }
    // All runs on a Mac share what macOS keeps for this identifier, so they take turns, however long that takes.
    // A run that ends in any way lets go.
    let turn = open(FileManager.default.temporaryDirectory.appending(path: windowIdentifier).path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
    guard turn >= 0 else { throw Failure("No file for taking turns: errno \(errno)") }
    defer { close(turn) }
    while flock(turn, LOCK_EX) != 0 { guard errno == EINTR else { throw Failure("No turn for the window check: errno \(errno)") } }
    defer { UserDefaults.standard.removePersistentDomain(forName: windowIdentifier) }
    // Each start finds what the one before it left. The first closes whatever an earlier run left.
    try start(closeStep)
    // As 0.7.0 saved it, with a title bar of its own above the content.
    let earlier = NSWindow(contentRect: .zero, styleMask: [.titled, .resizable], backing: .buffered, defer: true)
    earlier.isReleasedWhenClosed = false
    earlier.setFrame(earlierFrame, display: false)
    let app = windowIdentifier as CFString
    CFPreferencesSetAppValue("NSWindow Frame main" as CFString, earlier.frameDescriptor as CFString, app)
    CFPreferencesAppSynchronize(app)
    for step in ["expect a window, minimise", minimisedStep] { try start(step) }
    return true
}

/// The three starts share the same bundle identifier so macOS can restore the window and settings.
@MainActor func runWindowCheck(_ step: String) {
    guard Bundle.main.bundleIdentifier == windowIdentifier else { exit(2) }
    reportCrashesHere()
    guard checkAppearanceSetting() else { exit(1) }
    // The setting in macOS that keeps the windows of an app that quits.
    UserDefaults.standard.set(true, forKey: "NSQuitAlwaysKeepsWindows")
    let check = WindowCheck(step), order = Flowstate.goBehind
    Flowstate.goBehind = {
        if step != minimisedStep { order() }
        check.behind = true
        check.note("behind")
    }
    for name in [NSApplication.didFinishLaunchingNotification, NSApplication.didFinishRestoringWindowsNotification, NSWindow.didMiniaturizeNotification, NSWindow.didDeminiaturizeNotification] {
        NotificationCenter.default.addObserver(check, selector: #selector(WindowCheck.happened), name: name, object: nil)
    }
    Flowstate.started = { _ in
        Task {
            do { try await check.run() } catch {
                print(error.localizedDescription, check.story)
                exit(1)
            }
            // macOS saves the windows on the way out.
            NSApp.terminate(nil)
        }
    }
    Flowstate.main()
}

@MainActor private final class WindowCheck: NSObject {
    let step: String, begin = ContinuousClock.now
    var behind = false, broughtBack = false, story = [String]()
    /// The launch and what macOS restores, in either order. The app looks for its window in the turn after both.
    var ready = 0
    init(_ step: String) { self.step = step }

    var window: NSWindow? { NSApp.windows.first { $0.styleMask.contains(.titled) && $0.frame.width >= WorkspaceLayout.minimum.width } }

    func note(_ text: String) {
        let state = window.map { $0.isMiniaturized ? "minimised" : $0.isVisible ? "open" : "closed" } ?? "no window"
        story.append("\(begin.duration(to: .now).formatted(.units(allowed: [.milliseconds]))) \(text), \(state)")
    }

    @objc func happened(_ note: Notification) {
        self.note(note.name.rawValue)
        guard [NSApplication.didFinishLaunchingNotification, NSApplication.didFinishRestoringWindowsNotification].contains(note.name) else { return }
        broughtBack = window != nil
        DispatchQueue.main.async { DispatchQueue.main.async { self.ready += 1 } }
    }

    func wait(_ failure: String, _ done: () -> Bool) async throws {
        // Not until a time: a Mac that stops this for a while must not end it.
        for _ in 0..<1000 where !done() { try await Task.sleep(for: .milliseconds(20)) }
        guard done() else { throw Failure(failure) }
    }

    // The Projects screen still has the appearance’s inset when the window is minimised.
    func expect(_ appearance: WorkspaceAppearance) async throws {
        func keys(_ view: NSView) -> WorkspaceKeys.KeyView? {
            if let found = view as? WorkspaceKeys.KeyView { return found }
            for child in view.subviews { if let found = keys(child) { return found } }
            return nil
        }
        try await wait("The window did not follow \(appearance.rawValue) on \(step)") {
            guard let content = window?.contentView else { return false }
            content.layoutSubtreeIfNeeded()
            return UserDefaults.standard.string(forKey: ChosenAppearance.setting) == appearance.rawValue
                && keys(content)?.bounds.width == content.bounds.width - 2 * appearance.frame.edge
        }
    }

    func pick(_ appearance: WorkspaceAppearance) async throws {
        guard let settings = NSApp.mainMenu?.item(withTitle: "Settings")?.submenu else { throw Failure("No Settings menu") }
        settings.delegate?.menuNeedsUpdate?(settings)
        let menu = settings.item(withTitle: "Appearance")?.submenu ?? settings
        menu.delegate?.menuNeedsUpdate?(menu)
        guard let item = menu.item(withTitle: appearance.rawValue), item.isEnabled else { throw Failure("No \(appearance.rawValue) in \(menu.items.map(\.title))") }
        menu.performActionForItem(at: menu.index(of: item))
        try await expect(appearance)
    }

    func run() async throws {
        if step == closeStep {
            // Nothing to close if an earlier run left none and the app opens none.
            try? await wait("") { behind && window != nil }
            window?.close()
            try await wait("The window does not close") { window?.isVisible != true }
        } else if step == minimisedStep {
            try await wait("The window is not minimised again") { ready == 2 && window?.isMiniaturized == true }
            try await expect(.shell)
            // Only the launch can have opened it, and that is over.
            try await Task.sleep(for: .seconds(1))
            guard window?.isMiniaturized == true else { throw Failure("The app opened the minimised window") }
        } else {
            try await wait("No window") { behind && window?.isVisible == true }
            guard !broughtBack else { throw Failure("macOS did not remember that the window was closed, so this checks nothing") }
            guard let window else { throw Failure("No window") }
            guard window.frame == earlierFrame else { throw Failure("The window from 0.7.0 opens at \(window.frame)") }
            let title = window.frame.height - window.contentLayoutRect.height, lights = window.standardWindowButton(.closeButton).map { $0.convert($0.bounds, to: nil) } ?? .zero
            guard window.styleMask.contains(.fullSizeContentView), window.titlebarAppearsTransparent, window.titleVisibility == .hidden,
                  title == TopBar.height, abs(lights.midY - (window.frame.height - title / 2)) <= 0.5,
                  window.minSize == CGSize(width: WorkspaceLayout.minimum.width, height: WorkspaceLayout.minimum.height + title) else {
                throw Failure("The bar is \(TopBar.height) high, macOS’s \(title) with buttons at \(lights). Smallest \(window.minSize)")
            }
            try await pick(.islands)
            try await pick(.shell)
            window.miniaturize(nil)
            try await wait("The window cannot be minimised") { window.isMiniaturized }
        }
    }
}
