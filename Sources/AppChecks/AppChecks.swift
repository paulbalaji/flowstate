@testable import Flowstate
import Foundation

/// The checks of the app, on the same compiled library. The app that people download has none of this in it.
/// AppChecks workspace flowstate.app | AppChecks controls
@main @MainActor enum AppChecks {
    static func main() {
        let arguments = Array(CommandLine.arguments.dropFirst())
        switch arguments.first {
        case menuCheck where ProcessInfo.processInfo.environment["FLOWSTATE_HOME"] != nil:
            Flowstate.started = checkMenu
            runMacHost()
        case windowCheck where arguments.count == 2:
            guard let home = ProcessInfo.processInfo.environment["FLOWSTATE_HOME"] else { exit(2) }
            runWindowCheck(arguments[1], home: home)
        case "controls" where arguments.count == 1: exit(checkMacHost(controls: true))
        case "workspace" where arguments.count == 2:
            exit(checkMacHost(controls: false, packaged: URL(fileURLWithPath: arguments[1])))
        default:
            print("Usage: AppChecks workspace flowstate.app | AppChecks controls")
            exit(2)
        }
    }
}
