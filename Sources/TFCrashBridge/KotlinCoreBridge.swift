//
//  KotlinCoreBridge.swift
//
//  The one file that depends on BOTH the Kotlin XCFramework and TFCrashKit.
//
//  It is kept out of the TFCrashKit SPM package on purpose: that package holds the signal
//  handler and the view-tree walker, and keeping it free of the Kotlin binary is what lets
//  those be built and unit-tested on their own. Add this file to the host app target.
//
//  Two things about the generated Kotlin/Native API shape the code below, and both are easy to
//  get wrong:
//
//   1. **Kotlin enums are classes, not Swift enums.** `CaptureTrigger.tap` is a class property
//      returning an object. You cannot `switch` over them and they have no `rawValue`; compare
//      with `===` or read `.name`.
//   2. **Kotlin default arguments do not survive to Objective-C.** Every initialiser parameter
//      is required, so `CrashConfig(...)` here spells out all twenty-five.
//   3. **The Kotlin class `Monflo` shadows the module of the same name**, so
//      `Monflo.SomeType` will not resolve. TFCrashKit's mirror types therefore
//      carry a `Kit` prefix where they would otherwise collide, and unqualified names
//      here always mean the Kotlin ones.
//

import Foundation
import TFCrashKit
import Monflo // the Kotlin XCFramework

/// Adapts the Kotlin `Monflo` object to the `CrashCore` protocol TFCrashKit expects.
public final class KotlinCoreBridge: CrashCore {

    public init() {}

    public var isStarted: Bool { Monflo.shared.isStarted }

    // MARK: - Redaction

    public func activeRedactionRules() -> RedactionRules {
        let policy = Monflo.shared.activeRedactionPolicy()
        return RedactionRules(
            // `.name` is the Kotlin enum constant, e.g. "MASK_ALL", which is exactly the raw
            // value MaskLevel uses. Falling back to .maskAll keeps this fail-closed.
            maskLevel: KitMaskLevel(rawValue: policy.maskLevel.name) ?? .maskAll,
            maskImages: policy.maskImages,
            screenDenylist: Set(policy.screenDenylist.compactMap { $0 as? String }),
            textAllowlist: Set(policy.textAllowlist.compactMap { $0 as? String }),
            labelDenylist: Set(policy.labelDenylist.compactMap { $0 as? String })
        )
    }

    // MARK: - Frames

    public func beginFrameCapture(trigger: KitCaptureTrigger) -> Int64? {
        Monflo.shared.beginFrameCapture(trigger: kotlinTrigger(trigger))?.int64Value
    }

    public func abandonFrame() {
        Monflo.shared.abandonFrame()
    }

    public func submitFrame(
        sequence: Int64,
        root: Node,
        trigger: KitCaptureTrigger,
        width: Float,
        height: Float,
        density: Float,
        orientation: String?,
        touch: Touch?,
        captureCostMs: Int64
    ) {
        Monflo.shared.submitFrame(
            sequence: sequence,
            root: kotlinNode(root),
            trigger: kotlinTrigger(trigger),
            width: width,
            height: height,
            density: density,
            orientation: orientation,
            touch: touch.map {
                TouchPoint(x: $0.x, y: $0.y, targetLabel: $0.target)
            },
            captureCostMs: captureCostMs
        )
    }

    private func kotlinNode(_ node: Node) -> WireframeNode { tfKotlinNode(node) }

    // MARK: - Breadcrumbs & context

    public func leaveTapBreadcrumb(target: String?, frameSequence: Int64?) {
        Monflo.shared.leaveBreadcrumb(
            type: BreadcrumbType.tap,
            category: "touch",
            message: target ?? "unidentified",
            level: BreadcrumbLevel.info,
            data: [:],
            frameSequence: frameSequence.map { KotlinLong(longLong: $0) }
        )
    }

    public func setCurrentScreen(_ name: String?) {
        Monflo.shared.setCurrentScreen(screenName: name)
    }

    // MARK: - Errors

    public func recordHandledError(type: String, message: String?, stack: String?) {
        record(type: type, message: message, stack: stack, layer: .ios, fatal: false)
    }

    public func recordDartError(type: String, message: String?, stack: String?, fatal: Bool) {
        record(type: type, message: message, stack: stack, layer: .dart, fatal: fatal)
    }

    public func recordUncaughtException(
        type: String, message: String?, stack: String, timestampMs: Int64, sessionId: String
    ) -> Bool {
        guard Monflo.shared.activeSessionId == sessionId else { return false }
        let event = event(type: type, message: message, stack: stack, layer: .ios, fatal: true, timestampMs: timestampMs)
        Monflo.shared.persistFatalEvent(event: event)
        Monflo.shared.uploadFatalNow(event: event)
        return true
    }

    private func record(type: String, message: String?, stack: String?, layer: ErrorLayer, fatal: Bool) {
        Monflo.shared.recordError(
            event: event(type: type, message: message, stack: stack, layer: layer, fatal: fatal, timestampMs: Self.nowMs())
        )
    }

    private func event(
        type: String, message: String?, stack: String?, layer: ErrorLayer, fatal: Bool, timestampMs: Int64
    ) -> CrashEvent {
        // `Thread.callStackSymbols` text becomes real frames, so the error is grouped by where it
        // happened and a dSYM can add files and lines. Anything else is kept as text only.
        let parsed = layer == .ios ? stack.map { NativeCrashConverter.parseCallStack($0) } : nil

        return CrashEvent(
            id: UUID().uuidString,
            kind: fatal ? EventKind.crash : EventKind.handled,
            timestampMs: timestampMs,
            fatal: fatal,
            exception: ExceptionInfo(
                type: type,
                value: message,
                layer: layer,
                frames: (parsed?.frames ?? []).map {
                    StackFrame(
                        symbol: $0.symbol, file: nil, line: nil, column: nil,
                        instructionAddress: $0.address, module: $0.module, inApp: $0.isApp
                    )
                },
                rawStackTrace: stack,
                cause: nil,
                signal: nil,
                signalCode: nil,
                faultAddress: nil
            ),
            threads: [],
            binaryImages: (parsed?.images ?? []).map {
                BinaryImage(
                    name: $0.name, uuid: $0.uuid, baseAddress: $0.base,
                    size: KotlinLong(longLong: Int64($0.size)), arch: $0.arch
                )
            },
            diagnostic: nil
        )
    }

    public func recordPostMortem(
        type: String,
        message: String?,
        diagnostic: String?,
        timestampMs: Int64
    ) {
        Monflo.shared.recordError(
            event: CrashEvent(
                id: UUID().uuidString,
                kind: EventKind.postMortem,
                timestampMs: timestampMs,
                fatal: true,
                exception: ExceptionInfo(
                    type: type,
                    value: message,
                    layer: ErrorLayer.ios,
                    frames: [],
                    rawStackTrace: nil,
                    cause: nil,
                    signal: nil,
                    signalCode: nil,
                    faultAddress: nil
                ),
                threads: [],
                binaryImages: [],
                diagnostic: diagnostic
            )
        )
    }

    // MARK: - Lifecycle

    public func onForeground() { Monflo.shared.onForeground() }

    public func onBackground() { Monflo.shared.onBackground() }

    /// Copies the new network state into the core, then drains the outbox: a report queued while
    /// the network was unknown or metered goes out as soon as an unmetered path appears, not at
    /// the next launch.
    public func onNetworkChange() {
        CrashIOS.syncHostInfo()
        Monflo.shared.flush()
    }

    // MARK: - Enum translation

    static func nowMs() -> Int64 { Int64(Date().timeIntervalSince1970 * 1000) }

    private func kotlinTrigger(
        _ trigger: KitCaptureTrigger
    ) -> CaptureTrigger {
        switch trigger {
        case .tap: return CaptureTrigger.tap
        case .navigation: return CaptureTrigger.navigation
        case .periodic: return CaptureTrigger.periodic
        case .lifecycle: return CaptureTrigger.lifecycle
        case .manual: return CaptureTrigger.manual
        }
    }

    private func kotlinNodeType(_ type: NodeType) -> WireframeNodeType { tfKotlinNodeType(type) }
}

// MARK: - Request tracing

/// Every rule (hosts, consent, what is remembered) is in the shared `AppRequests`.
extension KotlinCoreBridge: TraceBridge {

    public var traceHosts: [String] { AppRequests.shared.tracedHosts }

    public func traceHeaders(url: String, traceparent: String?, baggage: String?) -> [String: String] {
        AppRequests.shared.headers(url: url, existingTraceparent: traceparent, existingBaggage: baggage)
    }

    public func traceFinished(
        method: String, url: String, traceparent: String?, statusCode: Int,
        error: String?, durationMs: Int64, saveHeader: String?
    ) {
        AppRequests.shared.finished(
            method: method, url: url, traceparent: traceparent, statusCode: Int32(statusCode),
            error: error, durationMs: durationMs, saveHeader: saveHeader
        )
    }
}

// MARK: - The app's log

extension KotlinCoreBridge: LogBridge {
    public func writeLog(
        level: String, message: String, stack: String?, attributes: [String: String], logger: String?, traceId: String?
    ) {
        MonfloLog.shared.write(
            level: level, message: message, stack: stack, attributes: attributes, logger: logger, traceId: traceId
        )
    }
}

/// The app's log, from Swift:
///
/// ```swift
/// MonfloLog.info("Loads opened", ["count": "12"])
/// MonfloLog.warning("Signature upload retried 3 times")
/// MonfloLog.error("Could not accept the load", error: error, ["loadId": id])
/// ```
///
/// Lines stay on the phone. A warning or an error saves the session in Monflo; a session with only
/// debug and info lines is never saved. Passwords, tokens and card numbers are replaced on the
/// phone, but a name or an address in a message can't be recognised: leave those out.
///
/// `error` is recorded as its type, domain and code, never its description, which can carry user
/// content. Safe from any thread; never waits for the network.
public extension MonfloLog {
    static func debug(_ message: String, _ attributes: [String: String] = [:], logger: String? = nil) {
        shared.write(level: "debug", message: message, stack: nil, attributes: attributes, logger: logger, traceId: nil)
    }

    static func info(_ message: String, _ attributes: [String: String] = [:], logger: String? = nil) {
        shared.write(level: "info", message: message, stack: nil, attributes: attributes, logger: logger, traceId: nil)
    }

    static func warning(_ message: String, error: Error? = nil, _ attributes: [String: String] = [:], logger: String? = nil) {
        shared.write(level: "warning", message: message, stack: describe(error), attributes: attributes, logger: logger, traceId: nil)
    }

    static func error(_ message: String, error: Error? = nil, _ attributes: [String: String] = [:], logger: String? = nil) {
        shared.write(level: "error", message: message, stack: describe(error), attributes: attributes, logger: logger, traceId: nil)
    }

    private static func describe(_ error: Error?) -> String? {
        guard let error else { return nil }
        let details = error as NSError
        let calls = Thread.callStackSymbols.dropFirst(2).prefix(40).joined(separator: "\n")
        return "\(String(reflecting: type(of: error))): \(details.domain) \(details.code)\n\(calls)"
    }
}

// MARK: - Performance

/// The core bridge is also the performance bridge, so `CrashBootstrap` and the Flutter plugin
/// find it with `core as? PerfBridge` and no host needs a second registration call.
///
/// Thin on purpose: every rule (sampling, caps, templating, denied hosts) is in the shared
/// `Performance`.
extension KotlinCoreBridge: PerfBridge {

    public var perfState: String { Performance.shared.stateName }

    public var perfIsCollecting: Bool { Performance.shared.isCollecting }

    public var perfNetworkSampleRate: Double { Performance.shared.activeNetworkSampleRate }

    public func perfShouldMeasureRequest() -> Bool { Performance.shared.shouldMeasureRequest() }

    public func perfRecordAppStart(cold: Bool, durationMs: Int64) {
        Performance.shared.recordAppStart(cold: cold, durationMs: durationMs)
    }

    public func perfRecordColdStartIfMissing(durationMs: Int64) {
        Performance.shared.recordColdStartIfMissing(durationMs: durationMs)
    }

    public func perfMarkScreenStart(_ screen: String) {
        Performance.shared.markScreenStart(screen: screen)
    }

    public func perfRecordScreenTtid(screen: String, durationMs: Int64) {
        Performance.shared.recordScreenTtid(screen: screen, durationMs: durationMs)
    }

    public func perfRecordScreenTtfd(screen: String, durationMs: Int64) {
        Performance.shared.recordScreenTtfd(screen: screen, durationMs: durationMs)
    }

    public func perfReportFullyDrawn(_ screen: String) {
        Performance.shared.reportFullyDrawn(screen: screen)
    }

    public func perfRecordFrames(screen: String?, total: Int64, slow: Int64, frozen: Int64, fromFlutter: Bool) {
        Performance.shared.recordFrames(
            screen: screen, total: total, slow: slow, frozen: frozen, fromFlutter: fromFlutter
        )
    }

    public func perfRecordHang(durationMs: Int64) {
        Performance.shared.recordHang(durationMs: durationMs, screen: nil)
    }

    /// `statusCode` 0 is the "no response" sentinel; Kotlin takes a nullable Int for it.
    public func perfRecordNetwork(method: String, url: String, statusCode: Int, durationMs: Int64) {
        Performance.shared.recordNetwork(
            method: method,
            url: url,
            statusCode: statusCode > 0 ? KotlinInt(int: Int32(statusCode)) : nil,
            durationMs: durationMs
        )
    }

    public func perfNoteRequest(method: String, url: String) {
        Performance.shared.noteRequest(method: method, url: url)
    }
}

// MARK: - Product analytics

/// The core bridge is also the analytics bridge, so `TouchObserver` finds it with
/// `core as? UsageBridge`. Every rule (consent, sampling, denylist, caps, rage taps, funnels)
/// is in the shared `Usage`.
extension KotlinCoreBridge: UsageBridge {

    public var usageIsCollecting: Bool { Usage.shared.isCollecting }

    public var usageFlutterReportsTaps: Bool { Usage.shared.flutterReportsTaps }

    public var usageHeatmapsEnabled: Bool { Usage.shared.heatmapsEnabled }

    public func usageSetFlutterReportsTaps(_ value: Bool) {
        Usage.shared.flutterReportsTaps = value
    }

    public func usageTrack(_ name: String) {
        Monflo.shared.track(name: name)
    }

    public func usageRecordTap(
        elementId: String?,
        x: Float,
        y: Float,
        normalizedX: Float,
        normalizedY: Float,
        landscape: Bool,
        coordinatesAllowed: Bool,
        interactive: Bool?
    ) {
        Usage.shared.recordTap(
            elementId: elementId,
            xPt: x,
            yPt: y,
            normalizedX: normalizedX,
            normalizedY: normalizedY,
            landscape: landscape,
            coordinatesAllowed: coordinatesAllowed,
            interactive: interactive.map { KotlinBoolean(bool: $0) }
        )
    }
}

/// Depth-first translation of the node tree.
///
/// A free function rather than a method because both bridges need it — the crash path submits a
/// tree and the QA path streams one — and neither should have to instantiate the other to get
/// at it. Recursion depth is bounded by the serializer's own cap (40 on UIKit), so this cannot
/// overflow the stack.
func tfKotlinNode(_ node: Node) -> WireframeNode {
    WireframeNode(
        type: tfKotlinNodeType(node.t),
        x: node.x,
        y: node.y,
        width: node.w,
        height: node.h,
        backgroundColor: node.bg,
        foregroundColor: node.fg,
        cornerRadius: node.r,
        opacity: node.o,
        masked: node.m,
        text: node.s,
        textLength: node.n.map { KotlinInt(int: Int32($0)) },
        textSize: node.ts.map { KotlinFloat(float: $0) },
        label: node.id,
        children: node.c.map(tfKotlinNode)
    )
}

func tfKotlinNodeType(_ type: NodeType) -> WireframeNodeType {
    switch type {
    case .container: return WireframeNodeType.container
    case .text: return WireframeNodeType.text
    case .input: return WireframeNodeType.input
    case .button: return WireframeNodeType.button
    case .image: return WireframeNodeType.image
    // Kotlin/Native escapes the Swift keyword as `switch_`.
    case .switch: return WireframeNodeType.switch_
    case .progress: return WireframeNodeType.progress
    case .list: return WireframeNodeType.list
    case .web: return WireframeNodeType.web
    case .opaque: return WireframeNodeType.opaque
    case .unknown: return WireframeNodeType.unknown
    }
}

// MARK: - QA live sessions

/// Adapts the Kotlin `QaMode` object to the `QaBridge` protocol TFCrashKit expects.
///
/// Two interop details do all the work here:
///
///  - **`NSData`, not `ByteArray`.** Building a `KotlinByteArray` from a Swift `Data` is a boxed
///    per-byte loop across the interop boundary; on a 1 MB response body that is a million
///    bridged calls. `QaIos` takes `NSData` and `memcpy`s it once. Swift bridges an `NSData`
///    parameter as `Data`, so the call sites below pass `Data` and no cast is needed — writing
///    `as NSData` there is a type error, not a no-op.
///  - **Sentinels, not optionals.** Kotlin/Native exposes a nullable `Long` as `KotlinLong?`, so
///    `-1` stands in for "no frame" and `0` for "no status code". Both are values a real one can
///    never take.
public final class KotlinQaBridge: QaBridge {

    public init() {}

    public var qaState: KitQaState {
        // Kotlin enum constants come across as `.name` strings. Anything unrecognised means a
        // version skew between the framework and this file; `.unavailable` is the safe reading.
        KitQaState(rawValue: QaIos.shared.state.lowercased()) ?? .unavailable
    }

    public var qaCapturesScreenshots: Bool { QaIos.shared.capturesScreenshots }
    public var qaCapturesFrames: Bool { QaIos.shared.capturesFrames }
    public var qaIsAvailable: Bool { QaIos.shared.isAvailable }
    public var qaMaskedViews: [String] { QaIos.shared.maskedViews }
    public var qaMasksAllText: Bool { QaIos.shared.masksAllText }
    public var qaMasksImages: Bool { QaIos.shared.masksImages }
    public var qaMasksSolid: Bool { QaIos.shared.masksSolid }
    public var qaRecordingStartedAtMs: Int64 { QaIos.shared.recordingStartedAtMs }
    public var qaRecordingSummary: String { QaIos.shared.recordingSummary }
    public var qaPortalURL: String? { QaIos.shared.portalUrl }

    private var listenerBox: QaListenerBox?

    public func qaSetObserver(_ observer: QaObserver?) {
        guard let observer else {
            QaIos.shared.setListener(listener: nil)
            listenerBox = nil
            return
        }
        // Retained here: Kotlin holds the listener weakly-ish through interop and a box that
        // only the call stack owned would be deallocated before the first callback.
        let box = QaListenerBox(observer: observer)
        listenerBox = box
        QaIos.shared.setListener(listener: box)
    }

    public func qaStartSession(title: String, reporter: String) {
        QaIos.shared.startSession(title: title, reporter: reporter)
    }

    public func qaEndSession(notes: String) {
        QaIos.shared.endSession(notes: notes)
    }

    public func qaRecordStep(
        kind: String,
        screen: String?,
        target: String?,
        details: String?,
        frameSequence: Int64
    ) {
        QaIos.shared.recordStep(
            kind: kind,
            screen: screen,
            target: target,
            details: details,
            frameSequence: frameSequence
        )
    }

    public func qaRecordLog(level: String, tag: String?, message: String) {
        QaIos.shared.recordLog(level: level, tag: tag, message: message)
    }

    public var qaUserReportsEnabled: Bool { QaIos.shared.userReportsEnabled }
    public var qaUserReportDisclosure: String { QaIos.shared.userReportDisclosure }

    public func qaBeginUserReport() -> String? {
        QaIos.shared.beginUserReport()
    }

    public func qaSubmitUserReport(draftId: String, description: String) -> KitUserReportResult {
        KitUserReportResult(rawValue: QaIos.shared.submitUserReport(draftId: draftId, description: description))
            ?? .notAllowed
    }

    public func qaDiscardUserReport(draftId: String) {
        QaIos.shared.discardUserReport(draftId: draftId)
    }

    public func qaTraceHeaders(url: String, traceparent: String?, baggage: String?) -> [String: String] {
        QaIos.shared.traceHeaders(url: url, traceparent: traceparent, baggage: baggage)
    }

    public func qaRecordNetwork(_ exchange: QaHttpExchange) {
        QaIos.shared.recordNetwork(
            method: exchange.method,
            url: exchange.url,
            statusCode: Int32(exchange.statusCode ?? 0),
            durationMs: exchange.durationMs,
            requestHeaders: exchange.requestHeaders,
            requestBody: exchange.requestBody,
            requestContentType: exchange.requestContentType,
            requestSizeBytes: exchange.requestSizeBytes,
            responseHeaders: exchange.responseHeaders,
            responseBody: exchange.responseBody,
            responseContentType: exchange.responseContentType,
            responseSizeBytes: exchange.responseSizeBytes,
            error: exchange.error
        )
    }

    public func qaRecordScreenshot(
        image: Data,
        contentType: String,
        width: Int,
        height: Int,
        scale: Float,
        screen: String?,
        note: String?,
        kind: String
    ) {
        QaIos.shared.recordScreenshot(
            image: image,
            contentType: contentType,
            width: Int32(width),
            height: Int32(height),
            scale: scale,
            screen: screen,
            note: note,
            kind: kind
        )
    }

    public func qaCaptureFailed() {
        QaIos.shared.captureFailed()
    }

    public func qaAcknowledgeNotice(_ accepted: Bool) {
        QaIos.shared.acknowledgeNotice(accepted: accepted)
    }

    public func qaRecordFrame(
        root: Node,
        trigger: KitCaptureTrigger,
        width: Float,
        height: Float,
        density: Float,
        orientation: String?,
        touch: Touch?
    ) {
        QaMode.shared.recordFrame(
            root: tfKotlinNode(root),
            trigger: trigger.rawValue,
            width: width,
            height: height,
            density: density,
            orientation: orientation,
            touch: touch.map { TouchPoint(x: $0.x, y: $0.y, targetLabel: $0.target) }
        )
    }
}

/// Bridges Kotlin's `QaListener` interface to the Swift `QaObserver` protocol.
private final class QaListenerBox: NSObject, QaListener {

    private weak var observer: QaObserver?

    init(observer: QaObserver) {
        self.observer = observer
    }

    /// `state` here is the *Kotlin* `QaState` — a class, not a Swift enum, so it has `.name`
    /// and no `rawValue`. TFCrashKit's mirror is `KitQaState` precisely so this line can name
    /// both without ambiguity.
    func onStateChanged(state: QaState) {
        observer?.qaStateChanged(KitQaState(rawValue: state.name.lowercased()) ?? .unavailable)
    }

    func onPortalUrl(url: String) {
        observer?.qaPortalURL(url)
    }

    func onNotice(message: String) {
        observer?.qaNotice(message)
    }

    /// Declines (frees the capture slot) when nobody is observing, rather than leaving the
    /// shared core waiting for an image that will never come.
    func onCaptureRequest(kind: String, scale: Float) {
        guard let observer else {
            QaIos.shared.captureFailed()
            return
        }
        observer.qaCaptureRequested(kind: kind, scale: scale)
    }

    /// Declines when nobody is observing: nothing records without an acknowledged notice.
    func onRecordingNotice(message: String) {
        guard let observer else {
            QaIos.shared.acknowledgeNotice(accepted: false)
            return
        }
        observer.qaRecordingNoticeRequested(message)
    }
}

// MARK: - Host integration

public enum CrashIOS {

    /// Builds a `CrashConfig`.
    ///
    /// A convenience wrapper because Kotlin default arguments are lost in the Objective-C
    /// interop: the generated initialiser requires all twenty-five parameters, and spelling them
    /// out at every call site is how one of them silently ends up wrong.
    ///
    /// `environment` is not needed: the server reads the environment from the API key. It only
    /// picks a default for the first launch, before the server's settings have arrived.
    public static func makeConfig(
        endpoint: String,
        apiKey: String,
        environment: String = "production",
        sessionContextEnabled: Bool = false,
        redactionPolicy: RedactionPolicy = RedactionPolicy.companion.STRICT,
        sessionContextSampleRate: Double = 0.05,
        maxFrames: Int32 = 30,
        captureThrottleMs: Int64 = 500,
        maxBreadcrumbs: Int32 = 100,
        maxDiskBytes: Int64 = 10 * 1024 * 1024,
        uploadOnUnmeteredOnly: Bool = true,
        maxUploadAttempts: Int32 = 5,
        initialRetryDelayMs: Int64 = 2_000,
        maxEnvelopeAgeMs: Int64 = 7 * 24 * 60 * 60 * 1000,
        installCrashHandlers: Bool = true,
        enableMetricKit: Bool = true,
        enableExitInfo: Bool = true,
        qaBaseUrl: String? = nil,
        debugLogging: Bool = false,
        performanceEnabled: Bool = true,
        performanceSampleRate: Double = 1.0,
        analyticsEnabled: Bool = true,
        analyticsSampleRate: Double = 1.0,
        autoSaveEnabled: Bool = true,
        crashUploadTimeoutMs: Int64 = 2_000
    ) -> CrashConfig {
        CrashConfig(
            endpoint: endpoint,
            apiKey: apiKey,
            environment: environment,
            sessionContextEnabled: sessionContextEnabled,
            redactionPolicy: redactionPolicy,
            sessionContextSampleRate: sessionContextSampleRate,
            maxFrames: maxFrames,
            captureThrottleMs: captureThrottleMs,
            maxBreadcrumbs: maxBreadcrumbs,
            maxDiskBytes: maxDiskBytes,
            uploadOnUnmeteredOnly: uploadOnUnmeteredOnly,
            maxUploadAttempts: maxUploadAttempts,
            initialRetryDelayMs: initialRetryDelayMs,
            maxEnvelopeAgeMs: maxEnvelopeAgeMs,
            installCrashHandlers: installCrashHandlers,
            enableMetricKit: enableMetricKit,
            enableExitInfo: enableExitInfo,
            qaBaseUrl: qaBaseUrl,
            debugLogging: debugLogging,
            performanceEnabled: performanceEnabled,
            performanceSampleRate: performanceSampleRate,
            analyticsEnabled: analyticsEnabled,
            analyticsSampleRate: analyticsSampleRate,
            autoSaveEnabled: autoSaveEnabled,
            crashUploadTimeoutMs: crashUploadTimeoutMs
        )
    }

    /// Builds a redaction policy from the strict default plus a screen denylist.
    public static func strictPolicy(
        screenDenylist: Set<String> = [],
        textAllowlist: Set<String> = []
    ) -> RedactionPolicy {
        RedactionPolicy(
            maskLevel: MaskLevel.maskAll,
            maskImages: true,
            screenDenylist: screenDenylist,
            textAllowlist: textAllowlist,
            labelDenylist: []
        )
    }

    /// The bridges `start` built.
    ///
    /// Exposed because a Flutter add-to-app host has to hand these to
    /// `MonfloPlugin.register(core:)` and `register(qaBridge:)`, and building a second
    /// pair for that would be two objects observing one recorder — which is one more than the
    /// recorder has listener slots for.
    public private(set) static var core: CrashCore?
    public private(set) static var qaBridge: QaBridge?

    /// What `start` returned, kept for the life of the app. It owns every observer, and most
    /// apps ignore the return value: without this it would be released at once and the app would
    /// record no screens, taps or pictures.
    public private(set) static var bootstrap: CrashBootstrap?

    /// Starts the SDK.
    ///
    /// Ordering is load-bearing:
    ///  1. convert crash records left by the previous process, so step 3 can find them;
    ///  2. start the Kotlin core;
    ///  3. install this process's handlers and observers.
    ///
    /// Collects nothing until `Monflo.shared.setConsent(level:)` is called.
    @discardableResult
    public static func start(config: CrashConfig) -> CrashBootstrap {
        let root = CrashBootstrap.defaultRootDirectory()

        CrashBootstrap.convertPendingNativeCrashes(rootDirectory: root)

        let core = KotlinCoreBridge()
        let qaBridge = KotlinQaBridge()
        Self.core = core
        Self.qaBridge = qaBridge
        let bootstrap = CrashBootstrap(
            core: core,
            // Passing the QA bridge does not enable QA mode. The QA menu opens only once the
            // server's per-app policy says yes *and* `setQaUnlocked(true)` has been called;
            // until then this costs one retained object.
            qaBridge: qaBridge,
            options: CrashBootstrapOptions(
                rootDirectory: root,
                installSignalHandlers: config.installCrashHandlers,
                enableMetricKit: config.enableMetricKit,
                captureLifecycleFrames: true
            )
        )

        // The signal handler must be armed against a directory that exists now, before any
        // session does. A per-process UUID rather than a fixed name so that a record left by a
        // previous launch is never overwritten by this one.
        let nativeSessionId = UUID().uuidString

        // publishHostInfo() runs inside bootstrap.start(); the Kotlin context provider is read
        // lazily at report time, so syncing right after is early enough.
        Self.bootstrap = bootstrap
        bootstrap.start(currentSessionId: nativeSessionId)
        syncHostInfo()

        // Before start, which is what writes the first lines and stakes the "still running" marker.
        IosHost.shared.log = { KitLog.write($0) }
        IosHost.shared.isDebuggerAttached = HostInfo.isDebuggerAttached

        Monflo.shared.start(
            config: config,
            fileStore: IosFileStore(),
            contextProvider: IosContextProvider()
        )

        Monflo.shared.setFrameRequester { [weak bootstrap] in bootstrap?.requestFrame() }

        // Consent is what creates a session. The handlers move to its folder as it begins, so a
        // crash is stored next to the steps and pictures that led to it.
        Monflo.shared.setSessionListener { [weak bootstrap] sessionId in
            bootstrap?.rehomeCrashHandlers(sessionId: sessionId)
            Monflo.shared.protectNativeSessionDirectory(sessionId: sessionId)
        }

        // Keep the startup sweep off the armed directory. Without this it is deleted out from
        // under the still-open file descriptor and native crashes are lost silently.
        Monflo.shared.protectNativeSessionDirectory(sessionId: nativeSessionId)

        return bootstrap
    }

    /// Moves the crash handlers onto the live session.
    ///
    /// `start` now does this by itself when consent creates a session, so there is no need to
    /// call it. Kept for apps that already do; calling it again changes nothing.
    public static func rehomeCrashHandlers(_ bootstrap: CrashBootstrap) {
        guard let sessionId = Monflo.shared.activeSessionId else {
            KitLog.write("Monflo [TFCrash] WARN no active session; crash handlers stay on the launch directory")
            return
        }
        bootstrap.rehomeCrashHandlers(sessionId: sessionId)
        Monflo.shared.protectNativeSessionDirectory(sessionId: sessionId)
    }

    /// The device-side half of the QA gate.
    ///
    /// The server decides whether this app *may* be recorded; this decides whether the tester
    /// in front of you *is* one. The SDK ships no default unlock gesture on purpose — a gesture
    /// that exists in every build is a gesture a driver will eventually find. Wire this to
    /// whatever the host already uses to identify staff: a debug menu, a support PIN, a claim on
    /// the signed-in account.
    public static func setQaUnlocked(_ unlocked: Bool) {
        QaIos.shared.setUnlocked(unlocked: unlocked)
    }

    /// Whether shaking the phone opens the SDK's menu: the QA menu for unlocked testers, "Report a
    /// problem" for everyone else. On by default, and the server still decides whether either
    /// exists. Turn it off when the app uses the shake gesture itself, and call `showShakeMenu()`.
    @MainActor
    public static func setShakeEnabled(_ enabled: Bool) {
        ShakeReporter.shared.isShakeEnabled = enabled
    }

    /// Opens what a shake would, for a menu item of your own. Does nothing while the server has
    /// both QA mode and shake to report off.
    @MainActor
    public static func showShakeMenu() {
        ShakeReporter.shared.show()
    }

    /// Declares that every sensitive SwiftUI view in the app is marked with `.monfloMasked()`.
    ///
    /// The capture config's `maskedViews` names can only match UIKit views. Until this is set, a
    /// tap on a SwiftUI screen keeps no heatmap coordinates whenever `maskedViews` has entries
    /// (the SDK can't tell what they would have hidden there), so SwiftUI apps get no heatmaps.
    /// Set it once you have marked signature pads, card fields, document previews and the like;
    /// taps inside a marked view still keep no coordinates. UIKit views are unaffected.
    public static func setSwiftUIMasksMarked(_ marked: Bool) {
        SwiftUIMasking.masksMarked = marked
    }

    /// Re-reads the QA policy. Called automatically on foreground; exposed for a host that wants
    /// the kill switch to take effect sooner than that.
    public static func refreshQaPolicy() {
        QaIos.shared.refreshPolicy()
    }

    /// Marks `screen` as fully drawn — its real content is on screen, not a placeholder.
    /// Reported as `screen_ttfd`, measured from when the screen's controller loaded. Optional;
    /// once per screen load, from any thread.
    public static func reportFullyDrawn(_ screen: String) {
        Monflo.shared.reportFullyDrawn(screen: screen)
    }

    /// Counts a product event such as `load_accepted`. The name must match
    /// `^[a-z][a-z0-9_]{1,47}$`; anything else is dropped. No properties, by design.
    public static func track(_ name: String) {
        Monflo.shared.track(name: name)
    }

    /// Reports an error the app caught and recovered from. It appears in the dashboard as "Handled".
    ///
    /// `message` is sent as written and is never redacted, so by default it holds only the error's
    /// domain and code. An error's own description can carry user content; pass one only if you
    /// know it doesn't.
    public static func recordError(_ error: Error, message: String? = nil) {
        let details = error as NSError
        core?.recordHandledError(
            type: String(reflecting: type(of: error)),
            message: message ?? "\(details.domain) \(details.code)",
            stack: Thread.callStackSymbols.dropFirst().joined(separator: "\n")
        )
    }

    /// Adds a line to the trail that is sent with the next crash or error. `message` and `data`
    /// are sent as written and are never redacted: no names, numbers or other user content.
    public static func leaveBreadcrumb(_ message: String, category: String = "app", data: [String: String] = [:]) {
        Monflo.shared.leaveBreadcrumb(
            type: BreadcrumbType.custom,
            category: category,
            message: message,
            level: BreadcrumbLevel.info,
            data: data,
            frameSequence: nil
        )
    }

    /// Adds the QA network interceptor to a session configuration the host builds itself.
    ///
    /// Required for anything not on `URLSession.shared` — Alamofire, or any client with a custom
    /// timeout. Without it those requests simply do not appear in the recording, which looks
    /// like the SDK is broken rather than like it was never asked.
    public static func instrument(_ configuration: URLSessionConfiguration) {
        QaURLProtocol.install(into: configuration)
    }

    /// Copies `HostInfo` (Swift) into `IosHostInfo` (Kotlin).
    ///
    /// Two objects rather than one because Kotlin/Native cannot read Swift statics, and the
    /// Swift layer should not have to depend on the Kotlin framework to record what it already
    /// knows. Call again after a network change if you want fresher values.
    public static func syncHostInfo() {
        let kotlin = IosHostInfo.shared
        kotlin.bundleId = HostInfo.bundleId
        kotlin.version = HostInfo.version
        kotlin.build = HostInfo.build
        kotlin.buildId = HostInfo.buildId
        kotlin.isDebugBuild = HostInfo.isDebugBuild
        kotlin.networkType = HostInfo.networkType
        kotlin.networkAvailable = HostInfo.networkAvailable
        kotlin.networkUnmetered = HostInfo.networkUnmetered
        kotlin.isJailbroken = HostInfo.isJailbroken
        kotlin.screenWidth = HostInfo.screenWidth.map { KotlinFloat(float: $0) }
        kotlin.screenHeight = HostInfo.screenHeight.map { KotlinFloat(float: $0) }
        kotlin.screenDensity = HostInfo.screenDensity.map { KotlinFloat(float: $0) }
        kotlin.batteryLevel = HostInfo.batteryLevel.map { KotlinFloat(float: $0) }
        kotlin.isCharging = HostInfo.isCharging.map { KotlinBoolean(bool: $0) }
        kotlin.isLowPowerMode = HostInfo.isLowPowerMode.map { KotlinBoolean(bool: $0) }
    }
}
