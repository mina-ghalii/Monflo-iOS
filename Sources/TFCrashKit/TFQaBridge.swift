import Foundation

/// What the bubble should be showing. Mirrors `TFKitQaState` in the shared Kotlin core.
public enum TFKitQaState: String {
    case unavailable
    case idle
    case starting
    case recording
    case ending
}

/// One captured HTTP exchange, as the interceptor sees it.
///
/// Raw on purpose: headers are unredacted and bodies are unmodified here, and they stay that way
/// until the shared core's `TFQaRedaction` gets them. Redacting in Swift as well would mean two
/// implementations of the same rules, and the one that drifted would be the one nobody read.
public struct TFQaHttpExchange {
    public let method: String
    public let url: String
    public let statusCode: Int?
    public let durationMs: Int64
    public let requestHeaders: [String: String]
    public let requestBody: Data?
    public let requestContentType: String?
    public let requestSizeBytes: Int64
    public let responseHeaders: [String: String]
    public let responseBody: Data?
    public let responseContentType: String?
    public let responseSizeBytes: Int64
    public let error: String?

    public init(
        method: String,
        url: String,
        statusCode: Int?,
        durationMs: Int64,
        requestHeaders: [String: String] = [:],
        requestBody: Data? = nil,
        requestContentType: String? = nil,
        requestSizeBytes: Int64 = -1,
        responseHeaders: [String: String] = [:],
        responseBody: Data? = nil,
        responseContentType: String? = nil,
        responseSizeBytes: Int64 = -1,
        error: String? = nil
    ) {
        self.method = method
        self.url = url
        self.statusCode = statusCode
        self.durationMs = durationMs
        self.requestHeaders = requestHeaders
        self.requestBody = requestBody
        self.requestContentType = requestContentType
        self.requestSizeBytes = requestSizeBytes
        self.responseHeaders = responseHeaders
        self.responseBody = responseBody
        self.responseContentType = responseContentType
        self.responseSizeBytes = responseSizeBytes
        self.error = error
    }
}

/// Told when the recorder's state changes, so the bubble can redraw.
public protocol TFQaObserver: AnyObject {
    func qaStateChanged(_ state: TFKitQaState)
    /// The portal URL for the recording that just started.
    func qaPortalURL(_ url: String)
    func qaNotice(_ message: String)

    /// Take an automatic screenshot (`kind` "auto") or video frame ("video") now, masked, at
    /// `scale` × the normal size, and hand it back with `qaRecordScreenshot(…kind:)` — or call
    /// `qaCaptureFailed()`. Only ever asked for in an internal build whose capture config reads
    /// pixels; the shared core checks again when the image arrives. Called on any thread.
    func qaCaptureRequested(kind: String, scale: Float)

    /// Show `message` before an automatic recording starts, then answer with
    /// `qaAcknowledgeNotice(_:)`. Nothing records until the answer is yes. Called on any thread.
    func qaRecordingNoticeRequested(_ message: String)
}

public extension TFQaObserver {
    /// Observers that predate capture modes capture nothing automatically.
    func qaCaptureRequested(kind: String, scale: Float) {}
    func qaRecordingNoticeRequested(_ message: String) {}
}

/// The QA half of the shared core, as this package needs it.
///
/// Separate from `TFCrashCore` rather than bolted onto it, for the same reason that package has
/// no Kotlin dependency at all: a host that does not want QA mode should be able to adopt
/// TFCrashKit without implementing any of this, and `TFCrashBootstrap` treats a nil bridge as
/// "no bubble" rather than as an error.
public protocol TFQaBridge: AnyObject {
    var qaState: TFKitQaState { get }
    var qaCapturesScreenshots: Bool { get }
    var qaCapturesFrames: Bool { get }

    /// Whether the bubble should be on screen. **Not** "is recording": an automatic
    /// `whole_session` recording on a production build records with no bubble at all.
    var qaIsAvailable: Bool { get }

    /// The capture config's `maskedViews`. Text inputs and secure fields are masked regardless.
    var qaMaskedViews: [String] { get }

    /// Epoch millis the running recording started at; 0 when nothing is recording.
    var qaRecordingStartedAtMs: Int64 { get }

    /// The portal link for the current or most recent recording (the server's `ready`).
    var qaPortalURL: String? { get }

    func qaSetObserver(_ observer: TFQaObserver?)

    func qaStartSession(title: String, reporter: String)
    func qaEndSession(notes: String)

    func qaRecordStep(
        kind: String,
        screen: String?,
        target: String?,
        details: String?,
        frameSequence: Int64
    )

    func qaRecordNetwork(_ exchange: TFQaHttpExchange)

    func qaRecordLog(level: String, tag: String?, message: String)

    /// `kind`: "manual" (button press), "auto" (cadence) or "video" (a video frame).
    func qaRecordScreenshot(
        image: Data,
        contentType: String,
        width: Int,
        height: Int,
        scale: Float,
        screen: String?,
        note: String?,
        kind: String
    )

    /// A requested automatic capture could not be produced.
    func qaCaptureFailed()

    /// The answer to `TFQaObserver.qaRecordingNoticeRequested`.
    func qaAcknowledgeNotice(_ accepted: Bool)

    func qaRecordFrame(
        root: TFNode,
        trigger: TFKitCaptureTrigger,
        width: Float,
        height: Float,
        density: Float,
        orientation: String?,
        touch: TFTouch?
    )
}

public extension TFQaBridge {
    var qaIsRecording: Bool { qaState == .recording || qaState == .starting }

    /// A manual screenshot — a person pressed the button.
    func qaRecordScreenshot(
        image: Data,
        contentType: String,
        width: Int,
        height: Int,
        scale: Float,
        screen: String?,
        note: String?
    ) {
        qaRecordScreenshot(
            image: image, contentType: contentType, width: width, height: height,
            scale: scale, screen: screen, note: note, kind: "manual"
        )
    }

    /// Adds a free-text note to the running recording's repro steps.
    func qaAddNote(_ text: String) {
        qaRecordStep(kind: "note", screen: nil, target: nil, details: text, frameSequence: -1)
    }
}
