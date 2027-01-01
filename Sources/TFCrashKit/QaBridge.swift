import Foundation

/// What the recorder is doing. Mirrors `KitQaState` in the shared Kotlin core.
public enum KitQaState: String {
    case unavailable
    case idle
    case starting
    case recording
    case ending
}

/// One captured HTTP exchange, as the interceptor sees it.
///
/// Raw on purpose: headers are unredacted and bodies are unmodified here, and they stay that way
/// until the shared core's `QaRedaction` gets them. Redacting in Swift as well would mean two
/// implementations of the same rules, and the one that drifted would be the one nobody read.
public struct QaHttpExchange {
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

/// Told when the recorder's state changes, so the QA menu can follow.
public protocol QaObserver: AnyObject {
    func qaStateChanged(_ state: KitQaState)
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

public extension QaObserver {
    /// Observers that predate capture modes capture nothing automatically.
    func qaCaptureRequested(kind: String, scale: Float) {}
    func qaRecordingNoticeRequested(_ message: String) {}
}

/// What sending a user report did. Mirrors `UserReportResult` in the shared Kotlin core.
public enum KitUserReportResult: String {
    case sent
    /// Another report went out moments ago.
    case tooSoon = "too_soon"
    /// The server has shake to report off for this app and environment.
    case disabled
    /// No consent to crash reports, or the draft was already answered.
    case notAllowed = "not_allowed"
}

/// The QA half of the shared core, as this package needs it.
///
/// Separate from `CrashCore` rather than bolted onto it, for the same reason that package has
/// no Kotlin dependency at all: a host that does not want QA mode should be able to adopt
/// TFCrashKit without implementing any of this, and `CrashBootstrap` treats a nil bridge as
/// "no QA menu" rather than as an error.
public protocol QaBridge: AnyObject {
    var qaState: KitQaState { get }
    var qaCapturesScreenshots: Bool { get }
    var qaCapturesFrames: Bool { get }

    /// Whether a shake may open the QA menu. **Not** "is recording": an automatic
    /// `whole_session` recording on a production build records with no menu at all.
    var qaIsAvailable: Bool { get }

    /// The capture config's `maskedViews`. Text inputs and secure fields are masked regardless.
    var qaMaskedViews: [String] { get }

    /// Whether pictures hide all text and all images too, and with a plain block instead of a
    /// blur (the capture config's `maskText`, `maskImages`, `maskStyle`).
    var qaMasksAllText: Bool { get }
    var qaMasksImages: Bool { get }
    var qaMasksSolid: Bool { get }

    /// Epoch millis the running recording started at; 0 when nothing is recording.
    var qaRecordingStartedAtMs: Int64 { get }

    /// One line for the menu: what a recording started now would hold.
    var qaRecordingSummary: String { get }

    /// The portal link for the current or most recent recording (the server's `ready`).
    var qaPortalURL: String? { get }

    func qaSetObserver(_ observer: QaObserver?)

    func qaStartSession(title: String, reporter: String)
    func qaEndSession(notes: String)

    func qaRecordStep(
        kind: String,
        screen: String?,
        target: String?,
        details: String?,
        frameSequence: Int64
    )

    func qaRecordNetwork(_ exchange: QaHttpExchange)

    /// W3C trace headers to set on a request before it is sent during a recording (`traceparent`,
    /// `baggage`), so the recorded exchange and the backend's log lines share one trace id. Empty
    /// for hosts outside the environment's `tracePropagationHosts`. See docs/BACKEND_LOGS_PLAN.md.
    func qaTraceHeaders(url: String, traceparent: String?, baggage: String?) -> [String: String]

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

    /// The answer to `QaObserver.qaRecordingNoticeRequested`.
    func qaAcknowledgeNotice(_ accepted: Bool)

    func qaRecordFrame(
        root: Node,
        trigger: KitCaptureTrigger,
        width: Float,
        height: Float,
        density: Float,
        orientation: String?,
        touch: Touch?
    )

    // Shake to report. These have defaults below, but must stay declared here: a member that
    // exists only in the extension is called statically, so the default would always win.

    /// Whether a shake should open the report dialog: the server's switch and consent.
    var qaUserReportsEnabled: Bool { get }

    /// The sentence under the dialog's text field, saying what Send sends.
    var qaUserReportDisclosure: String { get }

    /// Freezes the report window at the shake. The draft id to answer with, or nil when off.
    func qaBeginUserReport() -> String?

    /// Send: files the draft with what the person typed.
    func qaSubmitUserReport(draftId: String, description: String) -> KitUserReportResult

    /// Cancel: drops the draft; nothing is sent.
    func qaDiscardUserReport(draftId: String)
}

public extension QaBridge {
    var qaIsRecording: Bool { qaState == .recording || qaState == .starting }

    // Shake to report is off for a bridge that predates it.
    var qaUserReportsEnabled: Bool { false }
    var qaUserReportDisclosure: String { "" }
    func qaBeginUserReport() -> String? { nil }
    func qaSubmitUserReport(draftId: String, description: String) -> KitUserReportResult { .notAllowed }
    func qaDiscardUserReport(draftId: String) {}

    /// No trace propagation, for a bridge that predates it.
    func qaTraceHeaders(url: String, traceparent: String?, baggage: String?) -> [String: String] { [:] }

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

public extension QaBridge {
    // A bridge that says nothing gets the strict answer.
    var qaMasksAllText: Bool { true }
    var qaMasksImages: Bool { true }
    var qaMasksSolid: Bool { false }

    /// Everything a pixel capture must hide.
    var qaMaskRules: QaPixelMaskRules {
        QaPixelMaskRules(
            maskedViews: qaMaskedViews,
            hidesText: qaMasksAllText,
            hidesImages: qaMasksImages,
            solidStyle: qaMasksSolid
        )
    }
}
