import Darwin
import Foundation

/// POSIX signal handling for native crashes.
///
/// # Why this file looks the way it does
///
/// A signal handler runs on a process that is already broken. The only functions it may legally
/// call are the async-signal-safe ones — essentially `write`, `_exit`, `sigaction` and a handful
/// of others. `malloc` is **not** on that list, and in Swift almost everything allocates: String
/// interpolation, array growth, ARC retain/release traffic, dictionary access, even some
/// seemingly innocent stdlib calls. Calling any of them from here risks deadlocking on the malloc
/// lock the crashing thread may already hold, which turns a recoverable crash report into a hang.
///
/// So this file:
///  - allocates **every** buffer at install time, never inside the handler;
///  - opens the crash-record file descriptor at install time;
///  - writes raw bytes with `write(2)` only;
///  - emits a compact line format, not JSON — a JSON encoder allocates;
///  - warms up `backtrace()` once at install, because its first call allocates internally;
///  - restores the previous handler and re-raises, so other crash reporters still see the signal.
///
/// The record it writes is converted to the shared JSON format on the *next* launch, by
/// `TFNativeCrashConverter`, where allocation is free again.
///
/// # Known limitation
///
/// This catches BSD signals only, not Mach exceptions. A reporter that installs a Mach exception
/// port (Firebase Crashlytics does) will see the fault first and may never let the signal be
/// raised. See docs/INTEGRATION.md — you must decide which reporter owns crashes on iOS.
/// `sigaction` names both a struct and a function in Darwin; in type position Swift resolves it
/// to the function. This alias picks the struct.
private typealias CSigAction = Darwin.sigaction

public enum TFSignalHandler {

    private static let handledSignals: [Int32] = [
        SIGABRT, SIGBUS, SIGFPE, SIGILL, SIGSEGV, SIGSYS, SIGTRAP,
    ]

    /// Pre-allocated state. All of it exists before any signal can arrive.
    private nonisolated(unsafe) static var recordFD: Int32 = -1
    private nonisolated(unsafe) static var previousActions = [Int32: CSigAction]()
    private nonisolated(unsafe) static var frameBuffer =
        UnsafeMutablePointer<UnsafeMutableRawPointer?>.allocate(capacity: maxFrames)
    private nonisolated(unsafe) static var scratch =
        UnsafeMutablePointer<CChar>.allocate(capacity: scratchSize)
    private nonisolated(unsafe) static var installed = false
    /// Set on entry: a second fault, inside the handler, must not write over the first one's record.
    private nonisolated(unsafe) static var handling = false

    private static let maxFrames = 128
    private static let scratchSize = 64

    /// Installs the handlers, writing any record to `recordPath`.
    ///
    /// Call once, early, and from the main thread.
    public static func install(recordPath: String) {
        guard !installed else { return }

        // O_CREAT|O_WRONLY now, so the handler never has to open anything. O_TRUNC is applied at
        // install rather than at crash time for the same reason.
        recordFD = recordPath.withCString { path in
            open(path, O_CREAT | O_WRONLY | O_TRUNC, 0o600)
        }
        guard recordFD >= 0 else {
            TFKitLog.write("Monflo [TFCrash] ERROR could not open the crash record; native crashes will not be captured")
            return
        }

        // backtrace() allocates on its first invocation. Do that here, not in the handler.
        _ = backtrace(frameBuffer, Int32(maxFrames))
        TFCrashMessage.prepare()

        var action = CSigAction()
        action.__sigaction_u.__sa_sigaction = { signalNumber, info, context in
            TFSignalHandler.handle(signalNumber: signalNumber, info: info, context: context)
        }
        action.sa_flags = Int32(SA_SIGINFO | SA_ONSTACK)
        sigemptyset(&action.sa_mask)

        for sig in handledSignals {
            var previous = CSigAction()
            if sigaction(sig, &action, &previous) == 0 {
                previousActions[sig] = previous
            }
        }

        installed = true
    }

    /// Points the already-installed handlers at a different record file.
    ///
    /// The handlers are armed before any session exists, so the record initially lands in a
    /// throwaway directory. This swaps the descriptor once the real session is known, without
    /// touching the installed `sigaction`s — re-installing them would race with a crash.
    ///
    /// Opening the new descriptor *before* closing the old one matters: if the open fails the
    /// handler keeps a valid file to write to rather than being silently disarmed.
    public static func rearm(recordPath: String) {
        guard installed else { return }

        let newFD = recordPath.withCString { path in
            open(path, O_CREAT | O_WRONLY | O_TRUNC, 0o600)
        }
        guard newFD >= 0 else {
            TFKitLog.write("Monflo [TFCrash] ERROR could not re-arm the crash record; keeping the previous one")
            return
        }

        let oldFD = recordFD
        recordFD = newFD
        if oldFD >= 0 { close(oldFD) }
    }

    /// Removes our handlers and restores whatever was there before. Used by tests.
    public static func uninstall() {
        guard installed else { return }
        for (sig, var previous) in previousActions {
            sigaction(sig, &previous, nil)
        }
        previousActions.removeAll()
        if recordFD >= 0 { close(recordFD) }
        recordFD = -1
        installed = false
    }

    // MARK: - The handler itself. Everything below runs on a dying process.

    private static func handle(
        signalNumber: Int32,
        info: UnsafeMutablePointer<__siginfo>?,
        context: UnsafeMutableRawPointer?
    ) {
        if recordFD >= 0, !handling {
            handling = true
            writeCString("v1\n")

            writeCString("sig=")
            writeInt(Int(signalNumber))
            writeCString("\n")

            writeCString("code=")
            writeInt(Int(info?.pointee.si_code ?? 0))
            writeCString("\n")

            writeCString("addr=0x")
            writeHex(UInt(bitPattern: info?.pointee.si_addr))
            writeCString("\n")

            // Milliseconds: in whole seconds the crash could read as earlier than the tap that
            // caused it. `clock_gettime` is async-signal-safe, like `time`.
            var clock = timespec()
            clock_gettime(CLOCK_REALTIME, &clock)
            writeCString("ms=")
            writeInt(clock.tv_sec * 1000 + clock.tv_nsec / 1_000_000)
            writeCString("\n")

            writeCString("frames\n")
            let count = backtrace(frameBuffer, Int32(maxFrames))
            var index = 0
            while index < Int(count) {
                writeCString("0x")
                writeHex(UInt(bitPattern: frameBuffer[index]))
                writeCString("\n")
                index += 1
            }
            writeCString("end\n")

            // fsync rather than trusting the page cache: the process is about to be killed and
            // the kernel will not flush on our behalf.
            fsync(recordFD)

            // Last, and after the sync: the record is complete without it. Only for the signals a
            // runtime raises on purpose; for a bad access the text would be about something else.
            if signalNumber == SIGTRAP || signalNumber == SIGABRT || signalNumber == SIGILL {
                TFCrashMessage.withMessage { bytes, length in
                    writeCString("message\n")
                    _ = write(recordFD, bytes, length)
                }
                fsync(recordFD)
            }
        }

        // Restore and re-raise so the default handler — and any other crash reporter that chained
        // ahead of us — still produces its own report and the OS still records a tombstone.
        if var previous = previousActions[signalNumber] {
            sigaction(signalNumber, &previous, nil)
        } else {
            signal(signalNumber, SIG_DFL)
        }
        raise(signalNumber)
    }

    /// `write(2)` on a literal. Safe: string literals are statically allocated.
    private static func writeCString(_ text: StaticString) {
        _ = text.withUTF8Buffer { buffer in
            write(recordFD, buffer.baseAddress, buffer.count)
        }
    }

    /// Integer formatting without allocating, into the pre-allocated scratch buffer.
    private static func writeInt(_ value: Int) {
        var value = value
        var negative = false
        if value < 0 { negative = true; value = -value }

        var position = scratchSize
        repeat {
            position -= 1
            scratch[position] = CChar(UInt8(ascii: "0") + UInt8(value % 10))
            value /= 10
        } while value > 0 && position > 1

        if negative {
            position -= 1
            scratch[position] = CChar(UInt8(ascii: "-"))
        }
        _ = write(recordFD, scratch + position, scratchSize - position)
    }

    private static func writeHex(_ value: UInt) {
        let digits: StaticString = "0123456789abcdef"
        var value = value
        var position = scratchSize
        repeat {
            position -= 1
            let nibble = Int(value & 0xF)
            digits.withUTF8Buffer { scratch[position] = CChar(bitPattern: $0[nibble]) }
            value >>= 4
        } while value > 0 && position > 0
        _ = write(recordFD, scratch + position, scratchSize - position)
    }
}
