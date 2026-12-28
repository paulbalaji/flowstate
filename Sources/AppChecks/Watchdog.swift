import Foundation
import Grain
import os

/// `waitFor` cannot give up while something holds the main thread. This does, with the name of the check and the stack.
final class Watchdog: Sendable {
    static let shared = Watchdog()
    private let state = OSAllocatedUnfairLock(initialState: (name: "The start of the checks", silent: 0))

    func begin(_ name: String) { state.withLock { $0 = (name, 0) } }
    func moved() { state.withLock { $0.silent = 0 } }

    /// From the main thread, after `reportCrashesHere`, which prints the stack.
    func start(limit: Int = 60) {
        nonisolated(unsafe) let main = pthread_self()
        Thread.detachNewThread { [self] in
            while true {
                // Counts turns and not the time, which also passes while the whole process is stopped.
                Thread.sleep(forTimeInterval: 1)
                let now = state.withLock { $0.silent += 1; return $0 }
                guard now.silent >= limit else { continue }
                print("FAIL \(now.name) · The main thread has been stuck for \(limit) s, here:")
                fflush(stdout)
                pthread_kill(main, SIGABRT)
                Thread.sleep(forTimeInterval: 5)
                _exit(1)
            }
        }
    }
}
