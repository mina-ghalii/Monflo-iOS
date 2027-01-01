import Foundation

/// Semantic node types. Mirrors `WireframeNodeType` in the shared Kotlin core.
public enum NodeType: String, Codable {
    case container, text, input, button, image, `switch`, progress, list, web, opaque, unknown
}

/// Why a frame was captured. Mirrors `CaptureTrigger` in the shared Kotlin core.
///
/// The `Kit` prefix is not decoration: the Kotlin framework exports its own
/// `CaptureTrigger`, and because the Kotlin *class* `Monflo` shadows its own
/// *module* name, `Monflo.CaptureTrigger` does not resolve. Distinct names are
/// the only way for the bridge to refer to both.
public enum KitCaptureTrigger: String, Codable {
    case tap, navigation, periodic, manual, lifecycle
}

/// How much content may leave the device. Mirrors `MaskLevel` in the shared Kotlin core.
public enum KitMaskLevel: String, Codable {
    case maskAll = "MASK_ALL"
    case maskUserInput = "MASK_USER_INPUT"
    case maskNone = "MASK_NONE"
}

/// The subset of `RedactionPolicy` the UIKit serializer needs.
public struct RedactionRules {
    public let maskLevel: KitMaskLevel
    public let maskImages: Bool
    public let screenDenylist: Set<String>
    public let textAllowlist: Set<String>
    public let labelDenylist: Set<String>

    public init(
        maskLevel: KitMaskLevel = .maskAll,
        maskImages: Bool = true,
        screenDenylist: Set<String> = [],
        textAllowlist: Set<String> = [],
        labelDenylist: Set<String> = []
    ) {
        self.maskLevel = maskLevel
        self.maskImages = maskImages
        self.screenDenylist = screenDenylist
        self.textAllowlist = textAllowlist
        self.labelDenylist = labelDenylist
    }

    /// Mirrors `RedactionPolicy.allowsTextFor`. The denylist always wins; under `.maskAll` only
    /// an explicit allowlist entry permits text, so unlabelled text can never be captured.
    public func allowsText(label: String?, isUserInput: Bool) -> Bool {
        if let label, labelDenylist.contains(label) { return false }
        switch maskLevel {
        case .maskAll: return label.map { textAllowlist.contains($0) } ?? false
        case .maskUserInput: return !isUserInput
        case .maskNone: return true
        }
    }

    public func allowsImageContent() -> Bool {
        switch maskLevel {
        case .maskAll, .maskUserInput: return false
        case .maskNone: return !maskImages
        }
    }

    public func isScreenDenied(_ screenName: String?) -> Bool {
        guard let screenName else { return false }
        return screenDenylist.contains { $0.caseInsensitiveCompare(screenName) == .orderedSame }
    }

    public static let strict = RedactionRules()
}

/// A redacted view-tree node. Keys are short deliberately — see the Kotlin model for why.
public struct Node: Codable {
    public let t: NodeType
    public let x: Float
    public let y: Float
    public let w: Float
    public let h: Float
    public var bg: String?
    public var fg: String?
    public var r: Float
    public var o: Float
    public var m: Bool
    public var s: String?
    public var n: Int?
    public var ts: Float?
    public var id: String?
    public var c: [Node]

    public init(
        t: NodeType, x: Float, y: Float, w: Float, h: Float,
        bg: String? = nil, fg: String? = nil, r: Float = 0, o: Float = 1,
        m: Bool = true, s: String? = nil, n: Int? = nil, ts: Float? = nil,
        id: String? = nil, c: [Node] = []
    ) {
        self.t = t; self.x = x; self.y = y; self.w = w; self.h = h
        self.bg = bg; self.fg = fg; self.r = r; self.o = o
        self.m = m; self.s = s; self.n = n; self.ts = ts
        self.id = id; self.c = c
    }
}

public struct Touch: Codable {
    public let x: Float
    public let y: Float
    public let target: String?

    public init(x: Float, y: Float, target: String?) {
        self.x = x; self.y = y; self.target = target
    }
}

/// The shared Kotlin core, as this package needs it.
///
/// Keeping this a protocol is what lets the signal handler and the view-tree walker be built and
/// tested without the Kotlin XCFramework in the loop.
public protocol CrashCore: AnyObject {
    var isStarted: Bool { get }

    /// Redaction rules currently in force.
    func activeRedactionRules() -> RedactionRules

    /// Returns a sequence number if a frame should be captured, else nil.
    func beginFrameCapture(trigger: KitCaptureTrigger) -> Int64?

    /// Releases the in-flight guard when no frame will be produced after all.
    func abandonFrame()

    func submitFrame(
        sequence: Int64,
        root: Node,
        trigger: KitCaptureTrigger,
        width: Float,
        height: Float,
        density: Float,
        orientation: String?,
        touch: Touch?,
        captureCostMs: Int64
    )

    func leaveTapBreadcrumb(target: String?, frameSequence: Int64?)
    func setCurrentScreen(_ name: String?)
    func recordHandledError(type: String, message: String?, stack: String?)

    /// An error from Dart code. `fatal` means nothing in the app caught it.
    func recordDartError(type: String, message: String?, stack: String?, fatal: Bool)

    /// Reports a diagnostic recovered after the fact — a MetricKit payload, say.
    func recordPostMortem(type: String, message: String?, diagnostic: String?, timestampMs: Int64)

    /// An uncaught `NSException`, on the thread that is about to abort. Writes the report into the
    /// current session and tries to send it before the process ends, for a bounded time.
    ///
    /// Returns false when it was not written there: there is no session yet, or `sessionId` (the
    /// one the crash handlers write into) is another one. The record already on disk is then
    /// reported on the next launch, as before.
    func recordUncaughtException(type: String, message: String?, stack: String, timestampMs: Int64, sessionId: String) -> Bool

    func onForeground()
    func onBackground()

    /// The network path changed; `HostInfo`'s network fields already hold the new state.
    ///
    /// Called on the network monitor's queue. The core must re-read the host info here: it only
    /// copies it once at start, which is before the monitor's first answer, so without this the
    /// core thinks the device is on a metered network for the whole process and the
    /// unmetered-only upload policy holds every report back.
    func onNetworkChange()
}

public extension CrashCore {
    func onNetworkChange() {}
    func recordUncaughtException(type: String, message: String?, stack: String, timestampMs: Int64, sessionId: String) -> Bool { false }
}

/// The app's log, as the Flutter plugin needs it: found with `core as? LogBridge`. Swift code
/// calls `MonfloLog` instead.
public protocol LogBridge: AnyObject {
    /// `level` is `debug`, `info`, `warning` or `error`.
    func writeLog(
        level: String, message: String, stack: String?, attributes: [String: String], logger: String?, traceId: String?
    )
}
