import Foundation

/// What a check is at, for the crash line. Checks run beside each other, so the crash can also be in another one.
package func noteForCrash(_ text: String) { strlcpy(crashNote, text, 200) }
private nonisolated(unsafe) let crashNote = UnsafeMutablePointer<CChar>.allocate(capacity: 200)

/// For checks and test tools, before anything else. A crash ends with a FAIL line, the stack and exit code 1.
/// Otherwise macOS opens a window about it, on the screen of whoever is at the Mac.
package func reportCrashesHere() {
    crashNote[0] = 0
    var action = sigaction()
    action.sa_flags = SA_SIGINFO
    action.__sigaction_u.__sa_sigaction = { number, info, _ in
        // Only calls that are safe in the middle of a crash.
        func say(_ text: StaticString) { write(STDOUT_FILENO, text.utf8Start, text.utf8CodeUnitCount) }
        say("FAIL crashed with ")
        switch number {
        case SIGTRAP: say("SIGTRAP")
        case SIGILL: say("SIGILL")
        case SIGABRT: say("SIGABRT")
        case SIGSEGV: say("SIGSEGV")
        case SIGBUS: say("SIGBUS")
        default: say("SIGFPE")
        }
        // Near 0 is a missing object. In the middle of a mapped file it is a page that has gone.
        say(" at 0x")
        let address = UInt(bitPattern: info?.pointee.si_addr)
        for shift in stride(from: 60, through: 0, by: -4) {
            var digit = UInt8(address >> UInt(shift) & 15)
            digit += digit < 10 ? 48 : 87
            write(STDOUT_FILENO, &digit, 1)
        }
        if crashNote[0] != 0 {
            say(" during ")
            write(STDOUT_FILENO, crashNote, strlen(crashNote))
        }
        say("\n")
        withUnsafeTemporaryAllocation(of: UnsafeMutableRawPointer?.self, capacity: 40) { stack in
            backtrace_symbols_fd(stack.baseAddress, backtrace(stack.baseAddress, 40), STDOUT_FILENO)
        }
        _exit(1)
    }
    for number in [SIGTRAP, SIGILL, SIGABRT, SIGSEGV, SIGBUS, SIGFPE] { sigaction(number, &action, nil) }
}
