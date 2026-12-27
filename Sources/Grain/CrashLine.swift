import Foundation

/// For checks and test tools, before anything else. A crash ends with a FAIL line, the stack and exit code 1.
/// Otherwise macOS opens a window about it, on the screen of whoever is at the Mac.
package func reportCrashesHere() {
    for number in [SIGTRAP, SIGILL, SIGABRT, SIGSEGV, SIGBUS, SIGFPE] {
        signal(number) { _ in
            // Only calls that are safe in the middle of a crash.
            let line: StaticString = "FAIL crashed\n"
            write(STDOUT_FILENO, line.utf8Start, line.utf8CodeUnitCount)
            withUnsafeTemporaryAllocation(of: UnsafeMutableRawPointer?.self, capacity: 40) { stack in
                backtrace_symbols_fd(stack.baseAddress, backtrace(stack.baseAddress, 40), STDOUT_FILENO)
            }
            _exit(1)
        }
    }
}
