import os

/// The SDK's lines in the unified log, readable in Console and with
/// `log stream --predicate 'subsystem == "io.github.minaghalii.monflo"'` as well as under Xcode.
///
/// Marked public, because a private line reads `<private>` everywhere but in Xcode. That is safe
/// only as long as the SDK logs what it did and never what the app or its user did.
public enum TFKitLog {
    private static let logger = Logger(subsystem: "io.github.minaghalii.monflo", category: "sdk")

    public static func write(_ line: String) {
        logger.notice("\(line, privacy: .public)")
    }
}
