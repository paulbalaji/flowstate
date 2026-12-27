import AppKit
import Grain

/// What only the package can show. It starts like the app that people download, in the background and with a home of its own.
@MainActor func checkPackage(_ app: URL, _ root: URL) throws -> Bool {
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

    guard hasSession else { return false }
    func saved() -> NSDictionary {
        CFPreferencesCopyMultiple(nil, "com.paulbalaji.flowstate" as CFString, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
    }
    let before = saved(), home = root.appending(path: "Package")
    let running = Process(), output = home.appendingPathExtension("txt")
    try Data().write(to: output)
    _ = try Catalogue(at: home).save([workspacePhoto(root.appending(path: "package.jpg"), bytes: Data([1]))])
    running.executableURL = executable
    running.environment = ProcessInfo.processInfo.environment.merging(["FLOWSTATE_HOME": home.path, "FLOWSTATE_BACKGROUND": "1"]) { $1 }
    running.standardOutput = try FileHandle(forWritingTo: output)
    running.standardError = FileHandle.nullDevice
    func said() -> String { (try? String(contentsOf: output, encoding: .utf8)) ?? "" }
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
    try waitFor("The app does not open the last project") { ProjectList(home: home).records.first?.opened != nil }
    guard NSWorkspace.shared.frontmostApplication?.processIdentifier != running.processIdentifier else { throw Failure("The app came to the front") }
    // Quit as in the menu, so that everything it does on the way out happens.
    guard let quitting = NSRunningApplication(processIdentifier: running.processIdentifier), quitting.terminate() else { throw Failure("The app cannot be asked to quit") }
    try waitFor("The app does not quit") { !running.isRunning }
    guard running.terminationReason == .exit, running.terminationStatus == 0, said().isEmpty else {
        throw Failure("The app ended with \(running.terminationStatus). \(said())")
    }
    guard NSDictionary(contentsOf: home.appending(path: "Settings.plist"))?["testRun"] as? Bool == true else { throw Failure("The app does not keep its settings in its home") }
    guard saved() == before else { throw Failure("The app changed the user's settings") }
    return true
}

/// Starts the app in a process of its own, which closes its window and quits. The arguments stand for the setting in
/// macOS that keeps the windows of an app that quits.
let windowCheck = "--check-window"

@MainActor func checkReopening(_ root: URL) throws -> Bool {
    guard hasSession else { return false }
    for start in 1...2 {
        let app = Process(), output = Pipe()
        app.executableURL = Bundle.main.executableURL
        app.arguments = [windowCheck, "-ApplePersistence", "YES", "-NSQuitAlwaysKeepsWindows", "YES"]
        app.environment = ProcessInfo.processInfo.environment.merging(["FLOWSTATE_HOME": root.appending(path: "Window").path, "FLOWSTATE_BACKGROUND": "1"]) { $1 }
        app.standardOutput = output
        try app.run()
        defer { if app.isRunning { app.terminate(); app.waitUntilExit() } }
        try waitFor("The app did not quit at start \(start)") { !app.isRunning }
        guard app.terminationStatus == 0 else {
            throw Failure("Start \(start): " + String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))
        }
    }
    return true
}

/// Runs in the app that `checkReopening` starts.
@MainActor func checkWindow() {
    Task {
        func window() -> NSWindow? { NSApp.windows.first { $0.isVisible && $0.frame.width >= WorkspaceLayout.minimum.width } }
        for _ in 0..<100 where window() == nil { try await Task.sleep(for: .milliseconds(100)) }
        guard let window = window() else {
            print("No window after 10 s")
            exit(1)
        }
        window.performClose(nil)
        // macOS saves which windows are open a little later.
        try await Task.sleep(for: .seconds(2))
        NSApp.terminate(nil)
    }
}
