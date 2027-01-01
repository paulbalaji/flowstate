import AppKit
@testable import Flowstate
import Foundation
import Grain
import SwiftUI

/// A Mac that has never seen flowstate: no settings and a home that doesn't exist. `close` puts both back.
@MainActor final class NewMac {
    private let previous = ProcessInfo.processInfo.environment["FLOWSTATE_HOME"], keys = [ChosenAppearance.setting, AfterExport.converted], saved: [Any?]

    init(_ home: URL) throws {
        saved = keys.map { UserDefaults.standard.object(forKey: $0) }
        guard setenv("FLOWSTATE_HOME", home.path, 1) == 0 else { throw Failure("Cannot isolate project") }
        for key in keys { UserDefaults.standard.removeObject(forKey: key) }
    }

    func close() {
        if let previous { setenv("FLOWSTATE_HOME", previous, 1) } else { unsetenv("FLOWSTATE_HOME") }
        for (key, value) in zip(keys, saved) { UserDefaults.standard.set(value, forKey: key) }
    }
}

/// Every version so far leaves something behind, and each of these alone says that somebody has been here.
@MainActor func checkFirstOpen(_ root: URL) throws -> Bool {
    let defaults = UserDefaults.standard, manager = FileManager.default
    var wrong = [String]()
    func asks(_ name: String, _ expected: Bool = false, recents: [URL] = [], started: Bool = true, _ trace: (URL) throws -> Void) throws {
        // 0.1.0 had a folder of its own beside this one.
        let home = root.appending(path: "First open/\(name)/flowstate")
        let mac = try NewMac(home)
        defer { mac.close() }
        try trace(home)
        // A start reads the list and can move it, so it has to ask before.
        let found = started ? Projects().firstOpen : Projects.isFirstOpen(in: home, recents: recents)
        if found != expected { wrong.append(name) }
    }
    func write(_ text: String, _ file: URL) throws {
        try manager.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: file)
    }
    let away = URL(fileURLWithPath: "/Volumes/No such drive/Trip.flowstate")
    try asks("a new Mac", true) { _ in }
    try asks("the window of a start that was quit again", true) { _ in defaults.set("0 0 1320 830 0 0 1470 956 ", forKey: "NSWindow Frame first open") }
    defaults.removeObject(forKey: "NSWindow Frame first open")
    try asks("a catalogue of 0.1.0", started: false) { try write("", $0.deletingLastPathComponent().appending(path: "Silvergrain/Catalogue.sqlite")) }
    try asks("a catalogue of 0.2.0 to 0.6.0", started: false) { try write("", $0.appending(path: "Catalogue.sqlite")) }
    try asks("a list without projects, since 0.7.0") { try write(#"{"projects":[]}"#, $0.appending(path: "Projects/list.json")) }
    try asks("a damaged list") { try write("damaged", $0.appending(path: "Projects/list.json")) }
    try asks("a list that was put aside") { try write("damaged", $0.appending(path: "Projects/list damaged 1.json")) }
    try asks("a project on a drive that is away") { home in
        var list = ProjectList(home: home)
        _ = list.opened(away, identity: nil, bookmark: nil)
        guard ProjectList(home: home).records.count == 1 else { throw Failure("No list with a project on another drive") }
    }
    try asks("a recent project on a drive that is away", recents: [away], started: false) { _ in }
    try asks("any start since 0.9.0") { _ in defaults.set(true, forKey: AfterExport.converted) }
    try asks("an appearance chosen since 0.11.0") { _ in defaults.set(WorkspaceAppearance.glow.rawValue, forKey: ChosenAppearance.setting) }
    try asks("an explicit Dark") { _ in defaults.set(WorkspaceAppearance.dark.rawValue, forKey: ChosenAppearance.setting) }
    try asks("a folder that can’t be read", started: false) { home in
        try manager.createDirectory(at: home, withIntermediateDirectories: true)
        try manager.setAttributes([.posixPermissions: 0], ofItemAtPath: home.path)
    }
    try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.appending(path: "First open/a folder that can’t be read/flowstate").path)
    guard wrong.isEmpty else { throw Failure("Wrong on a Mac with " + wrong.joined(separator: ", ")) }
    return true
}
