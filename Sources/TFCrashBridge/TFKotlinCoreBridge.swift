//
//  TFKotlinCoreBridge.swift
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
//   1. **Kotlin enums are classes, not Swift enums.** `TFCaptureTrigger.tap` is a class property
//      returning an object. You cannot `switch` over them and they have no `rawValue`; compare
//      with `===` or read `.name`.
//   2. **Kotlin default arguments do not survive to Objective-C.** Every initialiser parameter
//      is required, so `TFCrashConfig(...)` here spells out all twenty-three.
//   3. **The Kotlin class `Monflo` shadows the module of the same name**, so
//      `Monflo.SomeType` will not resolve. TFCrashKit's mirror types therefore
//      carry a `TFKit` prefix where they would otherwise collide, and unqualified names
//      here always mean the Kotlin ones.
//

import Foundation
import TFCrashKit
import Monflo // the Kotlin XCFramework

/// Adapts the Kotlin `Monflo` object to the `TFCrashCore` protocol TFCrashKit expects.
public final class TFKotlinCoreBridge: TFCrashCore {

    public init() {}

    public var isStarted: Bool { Monflo.shared.isStarted }

    // MARK: - Redaction

    public func activeRedactionRules() -> TFRedactionRules {
        let policy = Monflo.shared.activeRedactionPolicy()
        return TFRedactionRules(
            // `.name` is the Kotlin enum constant, e.g. "MASK_ALL", which is exactly the raw
            // value TFMaskLevel uses. Falling back to .maskAll keeps this fail-closed.
            maskLevel: TFKitMaskLevel(rawValue: policy.maskLevel.name) ?? .maskAll,
            maskImages: policy.maskImages,
            screenDenylist: Set(policy.screenDenylist.compactMap { $0 as? String }),
            textAllowlist: Set(policy.textAllowlist.compactMap { $0 as? String }),
            labelDenylist: Set(policy.labelDenylist.compactMap { $0 as? String })
        )
    }

    // MARK: - Frames

    public func beginFrameCapture(trigger: TFKitCaptureTrigger) -> Int64? {
        Monflo.shared.beginFrameCapture(trigger: kotlinTrigger(trigger))?.int64Value
    }

    public func abandonFrame() {
        Monflo.shared.abandonFrame()
    }

    public func submitFrame(
        sequence: Int64,
        root: TFNode,
        trigger: TFKitCaptureTrigger,
        width: Float,
        height: Float,
        density: Float,
        orientation: String?,
        touch: TFTouch?,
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
                TFTouchPoint(x: $0.x, y: $0.y, targetLabel: $0.target)
            },
            captureCostMs: captureCostMs
        )
    }

    private func kotlinNode(_ node: TFNode) -> TFWireframeNode { tfKotlinNode(node) }

    // MARK: - Breadcrumbs & context

    public func leaveTapBreadcrumb(target: String?, frameSequence: Int64?) {
        Monflo.shared.leaveBreadcrumb(
            type: TFBreadcrumbType.tap,
            category: "touch",
            message: target ?? "unidentified",
            level: TFBreadcrumbLevel.info,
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

    private func record(type: String, message: String?, stack: String?, layer: TFErrorLayer, fatal: Bool) {
        // `Thread.callStackSymbols` text becomes real frames, so the error is grouped by where it
        // happened and a dSYM can add files and lines. Anything else is kept as text only.
        let parsed = layer == .ios ? stack.map { TFNativeCrashConverter.parseCallStack($0) } : nil

        Monflo.shared.recordError(
            event: TFCrashEvent(
                id: UUID().uuidString,
                kind: fatal ? TFEventKind.crash : TFEventKind.handled,
                timestampMs: Self.nowMs(),
                fatal: fatal,
                exception: TFExceptionInfo(
                    type: type,
                    value: message,
                    layer: layer,
                    frames: (parsed?.frames ?? []).map {
                        TFStackFrame(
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
                    TFBinaryImage(
                        name: $0.name, uuid: $0.uuid, baseAddress: $0.base,
                        size: KotlinLong(longLong: Int64($0.size)), arch: $0.arch
                    )
                },
                diagnostic: nil
            )
        )
    }

    public func recordPostMortem(
        type: String,
        message: String?,
        diagnostic: String?,
        timestampMs: Int64
    ) {
        Monflo.shared.recordError(
            event: TFCrashEvent(
                id: UUID().uuidString,
                kind: TFEventKind.postMortem,
                timestampMs: timestampMs,
                fatal: true,
                exception: TFExceptionInfo(
                    type: type,
                    value: message,
                    layer: TFErrorLayer.ios,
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
        TFCrashIOS.syncHostInfo()
        Monflo.shared.flush()
    }

    // MARK: - Enum translation

    static func nowMs() -> Int64 { Int64(Date().timeIntervalSince1970 * 1000) }

    private func kotlinTrigger(
        _ trigger: TFKitCaptureTrigger
    ) -> TFCaptureTrigger {
        switch trigger {
        case .tap: return TFCaptureTrigger.tap
        case .navigation: return TFCaptureTrigger.navigation
        case .periodic: return TFCaptureTrigger.periodic
        case .lifecycle: return TFCaptureTrigger.lifecycle
        case .manual: return TFCaptureTrigger.manual
        }
    }

    private func kotlinNodeType(_ type: TFNodeType) -> TFWireframeNodeType { tfKotlinNodeType(type) }
}

// MARK: - Performance

/// The core bridge is also the performance bridge, so `TFCrashBootstrap` and the Flutter plugin
/// find it with `core as? TFPerfBridge` and no host needs a second registration call.
///
/// Thin on purpose: every rule (sampling, caps, templating, denied hosts) is in the shared
/// `TFPerformance`.
extension TFKotlinCoreBridge: TFPerfBridge {

    public var perfState: String { TFPerformance.shared.stateName }

    public var perfIsCollecting: Bool { TFPerformance.shared.isCollecting }

    public var perfNetworkSampleRate: Double { TFPerformance.shared.activeNetworkSampleRate }

    public func perfShouldMeasureRequest() -> Bool { TFPerformance.shared.shouldMeasureRequest() }

    public func perfRecordAppStart(cold: Bool, durationMs: Int64) {
        TFPerformance.shared.recordAppStart(cold: cold, durationMs: durationMs)
    }

    public func perfRecordColdStartIfMissing(durationMs: Int64) {
        TFPerformance.shared.recordColdStartIfMissing(durationMs: durationMs)
    }

    public func perfMarkScreenStart(_ screen: String) {
        TFPerformance.shared.markScreenStart(screen: screen)
    }

    public func perfRecordScreenTtid(screen: String, durationMs: Int64) {
        TFPerformance.shared.recordScreenTtid(screen: screen, durationMs: durationMs)
    }

    public func perfRecordScreenTtfd(screen: String, durationMs: Int64) {
        TFPerformance.shared.recordScreenTtfd(screen: screen, durationMs: durationMs)
    }

    public func perfReportFullyDrawn(_ screen: String) {
        TFPerformance.shared.reportFullyDrawn(screen: screen)
    }

    public func perfRecordFrames(screen: String?, total: Int64, slow: Int64, frozen: Int64, fromFlutter: Bool) {
        TFPerformance.shared.recordFrames(
            screen: screen, total: total, slow: slow, frozen: frozen, fromFlutter: fromFlutter
        )
    }

    public func perfRecordHang(durationMs: Int64) {
        TFPerformance.shared.recordHang(durationMs: durationMs, screen: nil)
    }

    /// `statusCode` 0 is the "no response" sentinel; Kotlin takes a nullable Int for it.
    public func perfRecordNetwork(method: String, url: String, statusCode: Int, durationMs: Int64) {
        TFPerformance.shared.recordNetwork(
            method: method,
            url: url,
            statusCode: statusCode > 0 ? KotlinInt(int: Int32(statusCode)) : nil,
            durationMs: durationMs
        )
    }

    public func perfNoteRequest(method: String, url: String) {
        TFPerformance.shared.noteRequest(method: method, url: url)
    }
}

// MARK: - Product analytics

/// The core bridge is also the analytics bridge, so `TFTouchObserver` finds it with
/// `core as? TFUsageBridge`. Every rule (consent, sampling, denylist, caps, rage taps, funnels)
/// is in the shared `TFUsage`.
extension TFKotlinCoreBridge: TFUsageBridge {

    public var usageIsCollecting: Bool { TFUsage.shared.isCollecting }

    public var usageFlutterReportsTaps: Bool { TFUsage.shared.flutterReportsTaps }

    public var usageHeatmapsEnabled: Bool { TFUsage.shared.heatmapsEnabled }

    public func usageSetFlutterReportsTaps(_ value: Bool) {
        TFUsage.shared.flutterReportsTaps = value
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
        TFUsage.shared.recordTap(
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
func tfKotlinNode(_ node: TFNode) -> TFWireframeNode {
    TFWireframeNode(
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

func tfKotlinNodeType(_ type: TFNodeType) -> TFWireframeNodeType {
    switch type {
    case .container: return TFWireframeNodeType.container
    case .text: return TFWireframeNodeType.text
    case .input: return TFWireframeNodeType.input
    case .button: return TFWireframeNodeType.button
    case .image: return TFWireframeNodeType.image
    // Kotlin/Native escapes the Swift keyword as `switch_`.
    case .switch: return TFWireframeNodeType.switch_
    case .progress: return TFWireframeNodeType.progress
    case .list: return TFWireframeNodeType.list
    case .web: return TFWireframeNodeType.web
    case .opaque: return TFWireframeNodeType.opaque
    case .unknown: return TFWireframeNodeType.unknown
    }
}

// MARK: - QA live sessions

/// Adapts the Kotlin `TFQaMode` object to the `TFQaBridge` protocol TFCrashKit expects.
///
/// Two interop details do all the work here:
///
///  - **`NSData`, not `ByteArray`.** Building a `KotlinByteArray` from a Swift `Data` is a boxed
///    per-byte loop across the interop boundary; on a 1 MB response body that is a million
///    bridged calls. `TFQaIos` takes `NSData` and `memcpy`s it once. Swift bridges an `NSData`
///    parameter as `Data`, so the call sites below pass `Data` and no cast is needed — writing
///    `as NSData` there is a type error, not a no-op.
///  - **Sentinels, not optionals.** Kotlin/Native exposes a nullable `Long` as `KotlinLong?`, so
///    `-1` stands in for "no frame" and `0` for "no status code". Both are values a real one can
///    never take.
public final class TFKotlinQaBridge: TFQaBridge {

    public init() {}

    public var qaState: TFKitQaState {
        // Kotlin enum constants come across as `.name` strings. Anything unrecognised means a
        // version skew between the framework and this file; `.unavailable` is the safe reading.
        TFKitQaState(rawValue: TFQaIos.shared.state.lowercased()) ?? .unavailable
    }

    public var qaCapturesScreenshots: Bool { TFQaIos.shared.capturesScreenshots }
    public var qaCapturesFrames: Bool { TFQaIos.shared.capturesFrames }
    public var qaIsAvailable: Bool { TFQaIos.shared.isAvailable }
    public var qaMaskedViews: [String] { TFQaIos.shared.maskedViews }
    public var qaRecordingStartedAtMs: Int64 { TFQaIos.shared.recordingStartedAtMs }
    public var qaRecordingSummary: String { TFQaIos.shared.recordingSummary }
    public var qaPortalURL: String? { TFQaIos.shared.portalUrl }

    private var listenerBox: TFQaListenerBox?

    public func qaSetObserver(_ observer: TFQaObserver?) {
        guard let observer else {
            TFQaIos.shared.setListener(listener: nil)
            listenerBox = nil
            return
        }
        // Retained here: Kotlin holds the listener weakly-ish through interop and a box that
        // only the call stack owned would be deallocated before the first callback.
        let box = TFQaListenerBox(observer: observer)
        listenerBox = box
        TFQaIos.shared.setListener(listener: box)
    }

    public func qaStartSession(title: String, reporter: String) {
        TFQaIos.shared.startSession(title: title, reporter: reporter)
    }

    public func qaEndSession(notes: String) {
        TFQaIos.shared.endSession(notes: notes)
    }

    public func qaRecordStep(
        kind: String,
        screen: String?,
        target: String?,
        details: String?,
        frameSequence: Int64
    ) {
        TFQaIos.shared.recordStep(
            kind: kind,
            screen: screen,
            target: target,
            details: details,
            frameSequence: frameSequence
        )
    }

    public func qaRecordLog(level: String, tag: String?, message: String) {
        TFQaIos.shared.recordLog(level: level, tag: tag, message: message)
    }

    public var qaUserReportsEnabled: Bool { TFQaIos.shared.userReportsEnabled }
    public var qaUserReportDisclosure: String { TFQaIos.shared.userReportDisclosure }

    public func qaBeginUserReport() -> String? {
        TFQaIos.shared.beginUserReport()
    }

    public func qaSubmitUserReport(draftId: String, description: String) -> TFKitUserReportResult {
        TFKitUserReportResult(rawValue: TFQaIos.shared.submitUserReport(draftId: draftId, description: description))
            ?? .notAllowed
    }

    public func qaDiscardUserReport(draftId: String) {
        TFQaIos.shared.discardUserReport(draftId: draftId)
    }

    public func qaTraceHeaders(url: String, traceparent: String?, baggage: String?) -> [String: String] {
        TFQaIos.shared.traceHeaders(url: url, traceparent: traceparent, baggage: baggage)
    }

    public func qaRecordNetwork(_ exchange: TFQaHttpExchange) {
        TFQaIos.shared.recordNetwork(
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
        TFQaIos.shared.recordScreenshot(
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
        TFQaIos.shared.captureFailed()
    }

    public func qaAcknowledgeNotice(_ accepted: Bool) {
        TFQaIos.shared.acknowledgeNotice(accepted: accepted)
    }

    public func qaRecordFrame(
        root: TFNode,
        trigger: TFKitCaptureTrigger,
        width: Float,
        height: Float,
        density: Float,
        orientation: String?,
        touch: TFTouch?
    ) {
        TFQaMode.shared.recordFrame(
            root: tfKotlinNode(root),
            trigger: trigger.rawValue,
            width: width,
            height: height,
            density: density,
            orientation: orientation,
            touch: touch.map { TFTouchPoint(x: $0.x, y: $0.y, targetLabel: $0.target) }
        )
    }
}

/// Bridges Kotlin's `TFQaListener` interface to the Swift `TFQaObserver` protocol.
private final class TFQaListenerBox: NSObject, TFQaListener {

    private weak var observer: TFQaObserver?

    init(observer: TFQaObserver) {
        self.observer = observer
    }

    /// `state` here is the *Kotlin* `TFQaState` — a class, not a Swift enum, so it has `.name`
    /// and no `rawValue`. TFCrashKit's mirror is `TFKitQaState` precisely so this line can name
    /// both without ambiguity.
    func onStateChanged(state: TFQaState) {
        observer?.qaStateChanged(TFKitQaState(rawValue: state.name.lowercased()) ?? .unavailable)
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
            TFQaIos.shared.captureFailed()
            return
        }
        observer.qaCaptureRequested(kind: kind, scale: scale)
    }

    /// Declines when nobody is observing: nothing records without an acknowledged notice.
    func onRecordingNotice(message: String) {
        guard let observer else {
            TFQaIos.shared.acknowledgeNotice(accepted: false)
            return
        }
        observer.qaRecordingNoticeRequested(message)
    }
}

// MARK: - Host integration

public enum TFCrashIOS {

    /// Builds a `TFCrashConfig`.
    ///
    /// A convenience wrapper because Kotlin default arguments are lost in the Objective-C
    /// interop: the generated initialiser requires all twenty-three parameters, and spelling them
    /// out at every call site is how one of them silently ends up wrong.
    ///
    /// `environment` is not needed: the server reads the environment from the API key. It only
    /// picks a default for the first launch, before the server's settings have arrived.
    public static func makeConfig(
        endpoint: String,
        apiKey: String,
        environment: String = "production",
        sessionContextEnabled: Bool = false,
        redactionPolicy: TFRedactionPolicy = TFRedactionPolicy.companion.STRICT,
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
        analyticsSampleRate: Double = 1.0
    ) -> TFCrashConfig {
        TFCrashConfig(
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
            analyticsSampleRate: analyticsSampleRate
        )
    }

    /// Builds a redaction policy from the strict default plus a screen denylist.
    public static func strictPolicy(
        screenDenylist: Set<String> = [],
        textAllowlist: Set<String> = []
    ) -> TFRedactionPolicy {
        TFRedactionPolicy(
            maskLevel: TFMaskLevel.maskAll,
            maskImages: true,
            screenDenylist: screenDenylist,
            textAllowlist: textAllowlist,
            labelDenylist: []
        )
    }

    /// Starts the SDK.
    ///
    /// Ordering is load-bearing:
    ///  1. convert crash records left by the previous process, so step 3 can find them;
    ///  2. start the Kotlin core;
    ///  3. install this process's handlers and observers.
    ///
    /// Collects nothing until `Monflo.shared.setConsent(level:)` is called.
    /// The bridges `start` built.
    ///
    /// Exposed because a Flutter add-to-app host has to hand these to
    /// `MonfloPlugin.register(core:)` and `register(qaBridge:)`, and building a second
    /// pair for that would be two objects observing one recorder — which is one more than the
    /// recorder has listener slots for.
    public private(set) static var core: TFCrashCore?
    public private(set) static var qaBridge: TFQaBridge?

    @discardableResult
    public static func start(config: TFCrashConfig) -> TFCrashBootstrap {
        let root = TFCrashBootstrap.defaultRootDirectory()

        TFCrashBootstrap.convertPendingNativeCrashes(rootDirectory: root)

        let core = TFKotlinCoreBridge()
        let qaBridge = TFKotlinQaBridge()
        Self.core = core
        Self.qaBridge = qaBridge
        let bootstrap = TFCrashBootstrap(
            core: core,
            // Passing the QA bridge does not enable QA mode. The QA menu opens only once the
            // server's per-app policy says yes *and* `setQaUnlocked(true)` has been called;
            // until then this costs one retained object.
            qaBridge: qaBridge,
            options: TFCrashBootstrapOptions(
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
        bootstrap.start(currentSessionId: nativeSessionId)
        syncHostInfo()

        // Before start, which is what writes the first lines and stakes the "still running" marker.
        TFIosHost.shared.log = { TFKitLog.write($0) }
        TFIosHost.shared.isDebuggerAttached = TFHostInfo.isDebuggerAttached

        Monflo.shared.start(
            config: config,
            fileStore: TFIosFileStore(),
            contextProvider: TFIosContextProvider()
        )

        // Keep the startup sweep off the armed directory. Without this it is deleted out from
        // under the still-open file descriptor and native crashes are lost silently.
        Monflo.shared.protectNativeSessionDirectory(sessionId: nativeSessionId)

        return bootstrap
    }

    /// Moves the crash handlers onto the live session.
    ///
    /// Must be called after consent, because consent is what creates a session. Until then the
    /// handlers write into a throwaway directory and a crash arrives with no breadcrumbs.
    public static func rehomeCrashHandlers(_ bootstrap: TFCrashBootstrap) {
        guard let sessionId = Monflo.shared.activeSessionId else {
            TFKitLog.write("Monflo [TFCrash] WARN no active session; crash handlers stay on the launch directory")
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
        TFQaIos.shared.setUnlocked(unlocked: unlocked)
    }

    /// Whether shaking the phone opens the SDK's menu: the QA menu for unlocked testers, "Report a
    /// problem" for everyone else. On by default, and the server still decides whether either
    /// exists. Turn it off when the app uses the shake gesture itself, and call `showShakeMenu()`.
    @MainActor
    public static func setShakeEnabled(_ enabled: Bool) {
        TFShakeReporter.shared.isShakeEnabled = enabled
    }

    /// Opens what a shake would, for a menu item of your own. Does nothing while the server has
    /// both QA mode and shake to report off.
    @MainActor
    public static func showShakeMenu() {
        TFShakeReporter.shared.show()
    }

    /// Declares that every sensitive SwiftUI view in the app is marked with `.monfloMasked()`.
    ///
    /// The capture config's `maskedViews` names can only match UIKit views. Until this is set, a
    /// tap on a SwiftUI screen keeps no heatmap coordinates whenever `maskedViews` has entries
    /// (the SDK can't tell what they would have hidden there), so SwiftUI apps get no heatmaps.
    /// Set it once you have marked signature pads, card fields, document previews and the like;
    /// taps inside a marked view still keep no coordinates. UIKit views are unaffected.
    public static func setSwiftUIMasksMarked(_ marked: Bool) {
        TFSwiftUIMasking.masksMarked = marked
    }

    /// Re-reads the QA policy. Called automatically on foreground; exposed for a host that wants
    /// the kill switch to take effect sooner than that.
    public static func refreshQaPolicy() {
        TFQaIos.shared.refreshPolicy()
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
            type: TFBreadcrumbType.custom,
            category: category,
            message: message,
            level: TFBreadcrumbLevel.info,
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
        TFQaURLProtocol.install(into: configuration)
    }

    /// Copies `TFHostInfo` (Swift) into `TFIosHostInfo` (Kotlin).
    ///
    /// Two objects rather than one because Kotlin/Native cannot read Swift statics, and the
    /// Swift layer should not have to depend on the Kotlin framework to record what it already
    /// knows. Call again after a network change if you want fresher values.
    public static func syncHostInfo() {
        let kotlin = TFIosHostInfo.shared
        kotlin.bundleId = TFHostInfo.bundleId
        kotlin.version = TFHostInfo.version
        kotlin.build = TFHostInfo.build
        kotlin.buildId = TFHostInfo.buildId
        kotlin.isDebugBuild = TFHostInfo.isDebugBuild
        kotlin.networkType = TFHostInfo.networkType
        kotlin.networkAvailable = TFHostInfo.networkAvailable
        kotlin.networkUnmetered = TFHostInfo.networkUnmetered
        kotlin.isJailbroken = TFHostInfo.isJailbroken
        kotlin.screenWidth = TFHostInfo.screenWidth.map { KotlinFloat(float: $0) }
        kotlin.screenHeight = TFHostInfo.screenHeight.map { KotlinFloat(float: $0) }
        kotlin.screenDensity = TFHostInfo.screenDensity.map { KotlinFloat(float: $0) }
        kotlin.batteryLevel = TFHostInfo.batteryLevel.map { KotlinFloat(float: $0) }
        kotlin.isCharging = TFHostInfo.isCharging.map { KotlinBoolean(bool: $0) }
        kotlin.isLowPowerMode = TFHostInfo.isLowPowerMode.map { KotlinBoolean(bool: $0) }
    }
}
