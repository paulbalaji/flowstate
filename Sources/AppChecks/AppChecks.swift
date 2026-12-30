import AppKit
@testable import Flowstate
import Foundation
import Grain

/// The checks of the app, on the same compiled library. The app that people download has none of this in it.
/// AppChecks workspace flowstate.app | AppChecks controls | AppChecks everything flowstate.app
/// Each runs in pieces. FLOWSTATE_PART=0/3 runs those of `everything` that belong to the first of three Macs.
@main @MainActor enum AppChecks {
    static func main() {
        let arguments = Array(CommandLine.arguments.dropFirst())
        // Without one, for example over SSH, most checks would be left out and the app never started.
        guard hasSession else {
            print("FAIL AppChecks needs someone logged in on the screen of this Mac")
            exit(1)
        }
        switch arguments.first {
        case menuCheck where ProcessInfo.processInfo.environment["FLOWSTATE_HOME"] != nil:
            Flowstate.started = checkMenu
            runMacHost()
        case windowCheck where arguments.count == 2 && ProcessInfo.processInfo.environment["FLOWSTATE_HOME"] != nil:
            runWindowCheck(arguments[1])
        case "piece" where arguments.count == 2 && arguments[1] == "controls":
            endWithParent()
            exit(checkMacHost(controls: true))
        case "piece" where arguments.count == 3 && arguments[1] == "workspace":
            endWithParent()
            exit(checkMacHost(controls: false, packaged: URL(fileURLWithPath: arguments[2])))
        case "four" where arguments.count == 2: exit(runFour(arguments[1])) // TEMP
        case "workspace" where arguments.count == 2: exit(sideBySide([workspace(arguments[1])]))
        case "controls" where arguments.count == 1: exit(sideBySide([controls]))
        case "everything" where arguments.count == 2:
            // In twos and threes that take as long as each other on GitHub. Two of the longest and a third slow each other down.
            let parts = workspace(arguments[1])
            exit(sideBySide([[parts[0], controls[3]], [controls[0], controls[2]], [parts[1], parts[2], controls[1]]]))
        case "sequences" where arguments.count == 3, "orders" where arguments.count == 3:
            // Before a release: AppChecks sequences 1000 1 and AppChecks orders 300 1
            guard let count = Int(arguments[1]), count >= 0, let seed = UInt64(arguments[2]), seed <= UInt64.max - UInt64(count),
                  count > 0 || ProcessInfo.processInfo.environment["REPLAY"] != nil else {
                print("Expected a count and starting seed")
                exit(2)
            }
            exit(sequences(arguments[0], count, seed: seed))
        default:
            print("Usage: AppChecks workspace flowstate.app | AppChecks controls | AppChecks everything flowstate.app")
            exit(2)
        }
    }
}

@MainActor private func sequences(_ kind: String, _ count: Int, seed: UInt64) -> Int32 {
    reportCrashesHere()
    Watchdog.shared.start()
    setvbuf(stdout, nil, _IOLBF, 0)
    let home = FileManager.default.temporaryDirectory.appending(path: "home-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: home) }
    guard setenv("FLOWSTATE_HOME", home.path, 0) == 0, keepSettings(in: home) else { print("FAIL The settings are not separate"); return 1 }
    _ = NSApplication.shared.setActivationPolicy(.prohibited)
    do { return try (kind == "orders" ? runOrderSequences(count: count, seed: seed) : runEditSequences(count: count, seed: seed)) == 0 ? 0 : 1 } catch {
        print("FAIL \(error.localizedDescription)")
        return 1
    }
}

private typealias Piece = (arguments: [String], part: String)
private func workspace(_ app: String) -> [Piece] { (0..<3).map { (["workspace", app], "\($0)/3") } }
private let controls: [Piece] = (0..<4).map { (["controls"], "\($0)/4") }

/// The part of its work that this process does, and all of it without FLOWSTATE_PART.
func part() throws -> (index: Int, count: Int) {
    guard let text = ProcessInfo.processInfo.environment["FLOWSTATE_PART"] else { return (0, 1) }
    let numbers = text.split(separator: "/").map { Int($0) ?? -1 }
    guard numbers.count == 2, 0 <= numbers[0], numbers[0] < numbers[1] else { throw Failure("FLOWSTATE_PART is \(text), not index/count") }
    return (numbers[0], numbers[1])
}

/// Three at once, since each keeps about one core busy. Every one has a home of its own.
private func sideBySide(_ macs: [[Piece]]) -> Int32 {
    setvbuf(stdout, nil, _IOLBF, 0)
    do {
        let mine = try part()
        guard [1, macs.count].contains(mine.count) else { throw Failure("These pieces are for \(macs.count) Macs, not \(mine.count)") }
        var waiting = mine.count == 1 ? macs.flatMap(\.self) : macs[mine.index]
        var running = [(piece: Piece, process: Process)](), failed = false
        while !waiting.isEmpty || !running.isEmpty {
            while running.count < 3, !waiting.isEmpty {
                let piece = waiting.removeFirst(), process = Process()
                process.executableURL = Bundle.main.executableURL
                process.arguments = ["piece"] + piece.arguments
                var environment = ProcessInfo.processInfo.environment
                environment["FLOWSTATE_PART"] = piece.part
                if let home = environment["FLOWSTATE_HOME"] {
                    environment["FLOWSTATE_HOME"] = "\(home)/\(piece.arguments[0])-\(piece.part.prefix(1))"
                }
                process.environment = environment
                try process.run()
                running.append((piece, process))
            }
            usleep(50_000)
            let ended = running.filter { !$0.process.isRunning }
            running.removeAll { one in ended.contains { $0.process === one.process } }
            for (piece, process) in ended where process.terminationStatus != 0 {
                failed = true
                print("FAIL \(piece.arguments[0]) \(piece.part) ended with \(process.terminationStatus)")
            }
        }
        return failed ? 1 : 0
    } catch {
        print("FAIL \(error.localizedDescription)")
        return 1
    }
}

private nonisolated(unsafe) var parent: (any DispatchSourceProcess)?
/// Whoever stops AppChecks stops its pieces, too.
private func endWithParent() {
    let source = DispatchSource.makeProcessSource(identifier: getppid(), eventMask: .exit, queue: .global())
    source.setEventHandler { _exit(1) }
    source.resume()
    parent = source
}

@MainActor private func runFour(_ name: String) -> Int32 { // TEMP
    reportCrashesHere()
    Watchdog.shared.start()
    setvbuf(stdout, nil, _IOLBF, 0)
    let root = FileManager.default.temporaryDirectory.appending(path: "four-" + UUID().uuidString)
    try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    guard keepSettings(in: root) else { print("FAIL settings"); return 1 }
    setenv("FLOWSTATE_HOME", root.appending(path: "Home").path, 1)
    let start = ContinuousClock.now
    do {
        switch name {
        case "text": _ = try checkAppearancePanels(root)
        case "talk": _ = try checkAppearanceDialogues(root)
        case "marks": _ = try checkMarkCorners(root)
        default: print("?"); return 2
        }
        print("PASS \(name) in \(start.duration(to: .now))")
        return 0
    } catch { print("FAIL \(name) in \(start.duration(to: .now)): \(error.localizedDescription)"); return 1 }
}
