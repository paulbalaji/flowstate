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
    // An old script must not open the user's catalogue instead of checking something.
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
    try waitFor("The app has no catalogue") { FileManager.default.fileExists(atPath: home.appending(path: "Catalogue.sqlite").path) }
    guard NSWorkspace.shared.frontmostApplication?.processIdentifier != running.processIdentifier else { throw Failure("The app came to the front") }
    // Quit as in the menu, so that everything it does on the way out happens.
    guard let quitting = NSRunningApplication(processIdentifier: running.processIdentifier), quitting.terminate() else { throw Failure("The app cannot be asked to quit") }
    try waitFor("The app does not quit") { !running.isRunning }
    guard running.terminationReason == .exit, running.terminationStatus == 0, said().isEmpty else {
        throw Failure("The app ended with \(running.terminationStatus). \(said())")
    }
    guard NSDictionary(contentsOf: home.appending(path: "Settings.plist"))?["testRun"] as? Bool == true else { throw Failure("The app does not keep its settings in its home") }
    guard saved() == before else { throw Failure("The app changed the user's settings") }
}

/// Starts the app in a process of its own, which changes its window and quits.
let windowCheck = "--check-window"
private let minimisedStep = "expect it minimised"

@MainActor func checkReopening(_ root: URL) throws -> Bool {
    // macOS saves the windows of an app by the identifier in its signature. This one is never the user's app.
    let identifier = "com.paulbalaji.flowstate.windowcheck", bundle = root.appending(path: "Window.app")
    let folder = bundle.appending(path: "Contents/MacOS"), executable = folder.appending(path: "AppChecks")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try FileManager.default.copyItem(at: Bundle.main.executableURL!, to: executable)
    try (["CFBundleIdentifier": identifier, "CFBundleExecutable": "AppChecks", "CFBundlePackageType": "APPL"] as NSDictionary)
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
    // Each start finds what the one before it left. The first closes whatever an earlier run left.
    for step in ["close", "expect a window, minimise", minimisedStep] { try start(step) }
    return true
}

/// The app that `checkReopening` starts. It keeps its windows between starts, as the user's app does.
@MainActor func runWindowCheck(_ step: String, home: String) {
    guard keepSettings(in: URL(fileURLWithPath: home)) else { exit(1) }
    let settings = URL(fileURLWithPath: home).appending(path: "Settings").path as CFString
    CFPreferencesSetAppValue("ApplePersistence" as CFString, nil, settings)
    // The setting in macOS that keeps the windows of an app that quits.
    CFPreferencesSetAppValue("NSQuitAlwaysKeepsWindows" as CFString, true as CFBoolean, settings)
    Flowstate.ordersWindowBack = step != minimisedStep
    Flowstate.started = { _ in checkWindow(step) }
    Flowstate.main()
}

@MainActor private func checkWindow(_ step: String) {
    let minimised = step == minimisedStep
    func window() -> NSWindow? {
        NSApp.windows.first { (minimised ? $0.isMiniaturized : $0.isVisible) && $0.frame.width >= WorkspaceLayout.minimum.width }
    }
    Task {
        for _ in 0..<50 where window() == nil { try await Task.sleep(for: .milliseconds(100)) }
        if step == "close" {
            NSApp.windows.first { $0.styleMask.contains(.titled) }?.close()
            try await Task.sleep(for: .seconds(2))
            return NSApp.terminate(nil)
        }
        guard let window = window() else {
            print("no such window, only \(NSApp.windows.map { "visible \($0.isVisible), minimised \($0.isMiniaturized)" })")
            exit(1)
        }
        // Once the app has put its window behind the others.
        try await Task.sleep(for: .seconds(1))
        if !minimised { window.miniaturize(nil) }
        // macOS saves which windows are open a little later. A window that opens again by itself has done so by then.
        try await Task.sleep(for: .seconds(2))
        guard window.isMiniaturized else {
            print("the window did not stay minimised")
            exit(1)
        }
        NSApp.terminate(nil)
    }
}
