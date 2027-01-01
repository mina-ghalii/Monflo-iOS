import Foundation
import Network
import UIKit

/// Everything the Swift layer needs from the host at startup.
public struct CrashBootstrapOptions {
    /// The SDK's private directory — must match the Kotlin `FileStore` base directory.
    public let rootDirectory: String
    public let installSignalHandlers: Bool
    public let enableMetricKit: Bool
    public let captureLifecycleFrames: Bool
    /// Report the current screen automatically. Leave on unless the host already calls
    /// `setCurrentScreen` itself — the redaction screen denylist depends on it.
    public let trackScreens: Bool

    /// Let a shake open the QA menu when the server arms QA mode for this app.
    ///
    /// On does **not** mean the menu opens: it opens only when the server's per-app policy
    /// says yes *and* the host has unlocked QA mode. This flag is the third switch, for a host
    /// that wants to be certain the code cannot run at all.
    public let enableQaMode: Bool

    /// Register the QA network interceptor globally.
    ///
    /// Covers `URLSession.shared` and anything built on `.default`. A host with its own
    /// `URLSessionConfiguration` must additionally call `QaURLProtocol.install(into:)` — the
    /// global list is not consulted for a custom configuration.
    public let interceptNetwork: Bool

    /// Measure app starts, screen loads, frames, hangs and request timings
    /// (`docs/PERFORMANCE.md`). On does not mean anything is collected: the shared core decides
    /// from consent, the remote config and session sampling, and keeps only aggregates.
    public let trackPerformance: Bool

    /// Time `URLSession` requests for performance monitoring (metadata only). Hooks
    /// `URLSessionTask.resume`; see `PerfNetworkTracker` for what it does and does not touch.
    public let trackNetworkPerformance: Bool

    /// Listen for the shake gesture, which opens the QA menu for testers and "Report a problem" for
    /// everyone else. On does not mean anything happens: the server's capture config decides per
    /// app and environment, and both are off by default. Turn it off when the app uses the shake
    /// gesture for something else; `ShakeReporter.shared.show()` still opens the same thing.
    public let shakeToReport: Bool

    public init(
        rootDirectory: String = CrashBootstrap.defaultRootDirectory(),
        installSignalHandlers: Bool = true,
        enableMetricKit: Bool = true,
        captureLifecycleFrames: Bool = true,
        trackScreens: Bool = true,
        enableQaMode: Bool = true,
        interceptNetwork: Bool = true,
        trackPerformance: Bool = true,
        trackNetworkPerformance: Bool = true,
        shakeToReport: Bool = true
    ) {
        self.rootDirectory = rootDirectory
        self.installSignalHandlers = installSignalHandlers
        self.enableMetricKit = enableMetricKit
        self.captureLifecycleFrames = captureLifecycleFrames
        self.trackScreens = trackScreens
        self.enableQaMode = enableQaMode
        self.interceptNetwork = interceptNetwork
        self.trackPerformance = trackPerformance
        self.trackNetworkPerformance = trackNetworkPerformance
        self.shakeToReport = shakeToReport
    }
}

/// iOS entry point for the Swift half of the SDK.
///
/// Ordering matters and is not arbitrary:
///  1. **Convert pending native records first.** They were written by the previous process's
///     signal handler and must become `crash.json` before the Kotlin core scans for them.
///  2. Start the Kotlin core (the caller does this, then hands us the `CrashCore`).
///  3. Install handlers and observers for *this* process.
public final class CrashBootstrap {

    private let core: CrashCore
    private let qaBridge: QaBridge?
    private let perfBridge: PerfBridge?
    private let options: CrashBootstrapOptions
    private let touchObserver: TouchObserver
    private let metricKit: MetricKitCollector
    private var qaMenu: QaMenu?
    private let pathMonitor = NWPathMonitor()
    private let monitorQueue = DispatchQueue(label: "io.github.minaghalii.tfcrash.network")

    private var exceptionHandlerInstalled = false

    /// The session directory both crash handlers currently write into.
    private var armedSessionDirectory: String?

    /// - Parameter qaBridge: the QA half of the shared core. Pass nil to build without QA mode
    ///   at all; the QA menu, the interceptor and the screenshot path are then unreachable.
    /// - Parameter perfBridge: the performance half. Defaults to `core` when it conforms (the
    ///   Kotlin-backed bridge does); nil means no performance monitoring.
    public init(
        core: CrashCore,
        qaBridge: QaBridge? = nil,
        perfBridge: PerfBridge? = nil,
        options: CrashBootstrapOptions = .init()
    ) {
        self.core = core
        self.qaBridge = qaBridge
        self.perfBridge = perfBridge ?? (core as? PerfBridge)
        self.options = options
        self.touchObserver = TouchObserver(core: core, qaBridge: qaBridge)
        self.metricKit = MetricKitCollector(core: core)
    }

    /// Converts crash records left by the previous process.
    ///
    /// **Call this before starting the Kotlin core**, otherwise the core's scan for pending
    /// reports runs before the records exist and the crash is reported a launch late.
    @discardableResult
    public static func convertPendingNativeCrashes(
        rootDirectory: String = CrashBootstrap.defaultRootDirectory()
    ) -> Int {
        NativeCrashConverter.convertPending(rootDirectory: rootDirectory)
    }

    /// Installs handlers and observers for the current process.
    public func start(currentSessionId: String) {
        publishHostInfo()
        startNetworkMonitor()

        if options.installSignalHandlers {
            let sessionDir = (options.rootDirectory as NSString)
                .appendingPathComponent("tfcrash/sessions/\(currentSessionId)")
            try? FileManager.default.createDirectory(
                atPath: sessionDir,
                withIntermediateDirectories: true,
                attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
            )

            // The image table has to be captured now: the signal handler cannot walk dyld safely,
            // and the next launch has different ASLR slides.
            persistBinaryImages(to: sessionDir)

            armedSessionDirectory = sessionDir
            SignalHandler.install(
                recordPath: (sessionDir as NSString).appendingPathComponent("crash.native")
            )
            installUncaughtExceptionHandler()
            ExceptionHandlerStore.core = core
            ExceptionHandlerStore.recordPath =
                (sessionDir as NSString).appendingPathComponent("crash.exception.json")
        }

        if options.enableMetricKit {
            metricKit.start()
        }

        // Before the touch observer: the first frame should already know its screen.
        if options.trackScreens {
            ScreenTracker.start(core: core)
        }

        touchObserver.start()
        startQaModeIfConfigured()
        startShakeToReportIfConfigured()
        startPerformanceIfConfigured()
        startTracingIfConfigured()
        observeLifecycle()
    }

    /// Moves both crash handlers onto the real session directory.
    ///
    /// The handlers have to be armed during `start()`, before any session exists — a crash in
    /// the first seconds of launch still has to be caught. The result was that a crash record
    /// landed in a throwaway directory while the breadcrumbs and replay frames for the same
    /// run landed in the real session, and the backend reported them as two unrelated events:
    /// one with a stack and no context, one with context and no stack.
    ///
    /// Call this as soon as a session exists — in practice immediately after consent is
    /// granted, since that is what creates one.
    public func rehomeCrashHandlers(sessionId: String) {
        guard options.installSignalHandlers else { return }

        let sessionDir = (options.rootDirectory as NSString)
            .appendingPathComponent("tfcrash/sessions/\(sessionId)")
        guard sessionDir != armedSessionDirectory else { return }

        try? FileManager.default.createDirectory(
            atPath: sessionDir,
            withIntermediateDirectories: true,
            attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
        )

        // The image table is per-process, so it has to be copied to wherever the record now
        // lives — a stack without it cannot be symbolicated.
        persistBinaryImages(to: sessionDir)

        SignalHandler.rearm(
            recordPath: (sessionDir as NSString).appendingPathComponent("crash.native")
        )
        ExceptionHandlerStore.recordPath =
            (sessionDir as NSString).appendingPathComponent("crash.exception.json")

        armedSessionDirectory = sessionDir
    }

    public func stop() {
        touchObserver.stop()
        PerfMonitor.shared.stop()
        TraceTracker.bridge = nil
        ExceptionHandlerStore.core = nil
        metricKit.stop()
        QaURLProtocol.isRecording = false
        QaURLProtocol.sink = nil
        QaURLProtocol.traceHeaders = nil
        qaBridge?.qaSetObserver(nil)
        DispatchQueue.main.async { [qaMenu] in qaMenu?.teardown() }
        pathMonitor.cancel()
        NotificationCenter.default.removeObserver(self)
    }

    // MARK: - QA mode

    /// Wires the QA menu and the network interceptor.
    ///
    /// Note what is *not* here: any decision about whether QA mode is allowed. That answer comes
    /// from the server, through the bridge, and arrives asynchronously as a state change. All
    /// this does is make the UI able to react to it.
    private func startQaModeIfConfigured() {
        guard options.enableQaMode, let qaBridge else { return }

        qaBridge.qaSetObserver(self)

        if options.interceptNetwork {
            // Registered for the life of the process, not at Start Session: registering
            // mid-flight would miss every request already in the air, and `canInit` is one
            // boolean read when nothing is recording.
            QaURLProtocol.registerGlobally()
            QaURLProtocol.sink = { [weak qaBridge] exchange in
                qaBridge?.qaRecordNetwork(exchange)
            }
            QaURLProtocol.traceHeaders = { [weak qaBridge] request in
                qaBridge?.qaTraceHeaders(
                    url: request.url?.absoluteString ?? "",
                    traceparent: request.value(forHTTPHeaderField: "traceparent"),
                    baggage: request.value(forHTTPHeaderField: "baggage")
                ) ?? [:]
            }
        }

        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let menu = QaMenu(bridge: qaBridge)
            self.qaMenu = menu
            ShakeReporter.shared.install(menu: menu)
        }
    }

    /// Hooks the shake gesture. Whether a shake does anything is asked of the bridge at the time,
    /// so a config that arrives later, or switches it off, takes effect without a relaunch.
    private func startShakeToReportIfConfigured() {
        guard let qaBridge else { return }
        let listen = options.shakeToReport
        DispatchQueue.main.async { ShakeReporter.shared.install(bridge: qaBridge, listen: listen) }
    }

    /// App starts, screen TTID, frames, hangs and request timings. Collects nothing on its own —
    /// the shared core holds samples in memory until consent, remote config and sampling agree.
    private func startPerformanceIfConfigured() {
        guard options.trackPerformance, let perfBridge else { return }
        let start = { [options] in
            PerfMonitor.shared.start(bridge: perfBridge, measureNetwork: options.trackNetworkPerformance)
        }
        if Thread.isMainThread { start() } else { DispatchQueue.main.async(execute: start) }
    }

    /// Trace headers on the app's own API requests. Adds nothing until the environment lists a host
    /// and the person has consented; see `TraceTracker`.
    private func startTracingIfConfigured() {
        guard options.interceptNetwork, let trace = core as? TraceBridge else { return }
        TraceTracker.bridge = trace
        let install = { PerfNetworkTracker.install() }
        if Thread.isMainThread { install() } else { DispatchQueue.main.async(execute: install) }
    }

    /// `Library/Application Support/Monflo` — the same path the Kotlin `FileStore`
    /// computes. Kept in one place here so the two cannot drift apart silently.
    public static func defaultRootDirectory() -> String {
        let base = FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first?.path ?? NSTemporaryDirectory()
        return (base as NSString).appendingPathComponent("Monflo")
    }

    // MARK: - Private

    private func persistBinaryImages(to sessionDir: String) {
        let images = BinaryImages.snapshot()
        guard let data = try? JSONEncoder().encode(images) else { return }
        let path = (sessionDir as NSString).appendingPathComponent("images.json")
        try? data.write(to: URL(fileURLWithPath: path), options: .atomic)
    }

    /// Catches Objective-C `NSException`s, which do not arrive as signals until `abort()` runs.
    ///
    /// Chains to any previously installed handler. Firebase Crashlytics sits here too, and
    /// dropping its handler would silently disable it.
    private func installUncaughtExceptionHandler() {
        guard !exceptionHandlerInstalled else { return }
        exceptionHandlerInstalled = true

        ExceptionHandlerStore.previous = NSGetUncaughtExceptionHandler()

        NSSetUncaughtExceptionHandler { exception in
            ExceptionHandlerStore.handle(exception)
        }
    }

    private func publishHostInfo() {
        let bundle = Bundle.main
        let screen = UIScreen.main

        HostInfo.bundleId = bundle.bundleIdentifier ?? "unknown"
        HostInfo.version = bundle.infoDictionary?["CFBundleShortVersionString"] as? String ?? "unknown"
        HostInfo.build = bundle.infoDictionary?["CFBundleVersion"] as? String ?? "0"
        HostInfo.buildId = BinaryImages.snapshot().first?.uuid
        HostInfo.screenWidth = Float(screen.bounds.width)
        HostInfo.screenHeight = Float(screen.bounds.height)
        HostInfo.screenDensity = Float(screen.scale)
        HostInfo.isLowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
        HostInfo.isJailbroken = JailbreakCheck.isProbablyJailbroken()

        #if DEBUG
        HostInfo.isDebugBuild = true
        #else
        HostInfo.isDebugBuild = false
        #endif

        // Battery level is only meaningful once monitoring is on, and enabling it is a global
        // side effect on the host app. Read it if the app already wanted it; do not turn it on.
        if UIDevice.current.isBatteryMonitoringEnabled {
            HostInfo.batteryLevel = UIDevice.current.batteryLevel
            HostInfo.isCharging = UIDevice.current.batteryState == .charging
                || UIDevice.current.batteryState == .full
        }
    }

    private func startNetworkMonitor() {
        pathMonitor.pathUpdateHandler = { [weak self] path in
            HostInfo.networkAvailable = path.status == .satisfied
            // `isExpensive` covers cellular and personal hotspot — exactly the connections a
            // driver pays for, which is what the unmetered-only upload policy is about.
            HostInfo.networkUnmetered = path.status == .satisfied && !path.isExpensive
            HostInfo.networkType = {
                if path.usesInterfaceType(.wifi) { return "wifi" }
                if path.usesInterfaceType(.cellular) { return "cellular" }
                if path.usesInterfaceType(.wiredEthernet) { return "ethernet" }
                return path.status == .satisfied ? "other" : nil
            }()
            // The first answer arrives after start() has returned, so the core has to be told:
            // it would otherwise keep the "metered" it was given at launch and never upload.
            self?.core.onNetworkChange()
        }
        pathMonitor.start(queue: monitorQueue)
    }

    /// A wireframe of what is on screen now, from any thread. Not of a Flutter screen: this walk
    /// sees one block there, and Dart's last frame says more.
    public func requestFrame() {
        DispatchQueue.main.async { [weak self] in
            guard let self, UIApplication.shared.applicationState != .background,
                  let window = Self.keyWindow(), !Self.hasFlutter(window) else { return }
            self.touchObserver.captureFrame(window: window, trigger: .lifecycle, touch: nil)
        }
    }

    private static func hasFlutter(_ view: UIView) -> Bool {
        !view.isHidden && (String(describing: type(of: view)).hasPrefix("FlutterView")
            || view.subviews.contains(where: hasFlutter))
    }

    private func observeLifecycle() {
        let center = NotificationCenter.default
        center.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            self.core.onForeground()
            if self.options.captureLifecycleFrames, let window = Self.keyWindow() {
                self.touchObserver.captureFrame(window: window, trigger: .lifecycle, touch: nil)
            }
        }

        // Backgrounding is the clean-exit marker: there is no reliable "about to terminate"
        // callback on iOS, and this is the last moment we are certain to be alive.
        center.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.finishInBackground()
        }
    }

    /// Asks for a few seconds after the app leaves the screen. Without them iOS freezes the
    /// process while the last requests are on their way: a saved session would miss its end, and
    /// the server would wait for a phone that said nothing.
    private func finishInBackground() {
        let app = UIApplication.shared
        var task = UIBackgroundTaskIdentifier.invalid
        let end = {
            guard task != .invalid else { return }
            app.endBackgroundTask(task)
            task = .invalid
        }
        task = app.beginBackgroundTask(withName: "Monflo", expirationHandler: end)
        core.onBackground()
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.backgroundSeconds, execute: end)
    }

    private static let backgroundSeconds = 8.0

    private static func keyWindow() -> UIWindow? {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .first { $0.isKeyWindow }
    }
}

/// Mutable host state the Kotlin core reads. Mirrored into `IosHostInfo` by the bridge.
public enum HostInfo {
    public nonisolated(unsafe) static var bundleId = "unknown"
    public nonisolated(unsafe) static var version = "unknown"
    public nonisolated(unsafe) static var build = "0"
    public nonisolated(unsafe) static var buildId: String?
    public nonisolated(unsafe) static var isDebugBuild = false
    public nonisolated(unsafe) static var networkType: String?
    public nonisolated(unsafe) static var networkAvailable = true
    public nonisolated(unsafe) static var networkUnmetered = false
    public nonisolated(unsafe) static var isJailbroken = false

    /// Whether this process runs under Xcode's debugger, which ends it with a kill.
    public static var isDebuggerAttached: Bool {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var name: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        guard sysctl(&name, 4, &info, &size, nil, 0) == 0 else { return false }
        return info.kp_proc.p_flag & P_TRACED != 0
    }
    public nonisolated(unsafe) static var screenWidth: Float?
    public nonisolated(unsafe) static var screenHeight: Float?
    public nonisolated(unsafe) static var screenDensity: Float?
    public nonisolated(unsafe) static var batteryLevel: Float?
    public nonisolated(unsafe) static var isCharging: Bool?
    public nonisolated(unsafe) static var isLowPowerMode: Bool?
}

/// Holds the `NSException` handler's state.
///
/// An `NSSetUncaughtExceptionHandler` callback is a bare C function pointer and cannot capture
/// context, so the state it needs lives here. This path is less constrained than the signal
/// handler — the Obj-C runtime is still functional when an exception goes uncaught — so ordinary
/// Foundation calls are acceptable.
enum ExceptionHandlerStore {
    nonisolated(unsafe) static var previous: (@convention(c) (NSException) -> Void)?
    nonisolated(unsafe) static var recordPath: String?
    nonisolated(unsafe) static weak var core: CrashCore?

    static func handle(_ exception: NSException) {
        defer { previous?(exception) }
        guard let recordPath else { return }

        let timestampMs = Int64(Date().timeIntervalSince1970 * 1000)
        let payload: [String: Any] = [
            "type": exception.name.rawValue,
            "value": exception.reason ?? "",
            "frames": exception.callStackSymbols,
            "returnAddresses": exception.callStackReturnAddresses.map { "0x" + String($0.uintValue, radix: 16) },
            "ts": timestampMs,
        ]

        guard let data = try? JSONSerialization.data(withJSONObject: payload) else { return }
        try? data.write(to: URL(fileURLWithPath: recordPath), options: .atomic)

        // The record is safe on disk. An uncaught exception, unlike a signal, leaves a process
        // that still works, so the report can also go out now. The converter drops the record
        // above when it finds the one this writes.
        let directory = (recordPath as NSString).deletingLastPathComponent
        _ = core?.recordUncaughtException(
            type: exception.name.rawValue,
            message: exception.reason,
            stack: exception.callStackSymbols.joined(separator: "\n"),
            timestampMs: timestampMs,
            sessionId: (directory as NSString).lastPathComponent
        )
    }
}

/// Best-effort jailbreak heuristic.
///
/// Not a security control: anything actively hiding defeats it trivially. It exists only because
/// jailbroken devices produce disproportionate crash noise and it helps triage explain a cluster.
enum JailbreakCheck {
    static func isProbablyJailbroken() -> Bool {
        #if targetEnvironment(simulator)
        return false
        #else
        let suspiciousPaths = [
            "/Applications/Cydia.app",
            "/Library/MobileSubstrate/MobileSubstrate.dylib",
            "/bin/bash",
            "/usr/sbin/sshd",
            "/etc/apt",
            "/private/var/lib/apt/",
        ]
        if suspiciousPaths.contains(where: FileManager.default.fileExists(atPath:)) {
            return true
        }
        // A sandboxed app cannot write outside its container.
        let probe = "/private/tfcrash.probe"
        do {
            try "probe".write(toFile: probe, atomically: true, encoding: .utf8)
            try? FileManager.default.removeItem(atPath: probe)
            return true
        } catch {
            return false
        }
        #endif
    }
}

// MARK: - QA observation

extension CrashBootstrap: QaObserver {
    /// One observer, two jobs: update the QA menu, and arm or disarm the network interceptor.
    ///
    /// Both on the same transition, from the same callback, on purpose. Two observers of one
    /// state is two things that can disagree about it — and the disagreement worth avoiding here
    /// is "the menu says idle while the interceptor is still capturing request bodies".
    public func qaStateChanged(_ state: KitQaState) {
        QaURLProtocol.isRecording = (state == .recording || state == .starting)
        DispatchQueue.main.async { [weak self] in
            self?.qaMenu?.update(state: state)
        }
    }

    public func qaPortalURL(_ url: String) {
        DispatchQueue.main.async { [weak self] in
            self?.qaMenu?.showPortal(url)
        }
    }

    public func qaNotice(_ message: String) {
        DispatchQueue.main.async { [weak self] in
            self?.qaMenu?.showNotice(message)
        }
    }

    /// An `auto` or `video` capture the shared core asked for. It only asks in an internal build
    /// whose capture config reads pixels, and refuses the image again if production ever
    /// produced one.
    public func qaCaptureRequested(kind: String, scale: Float) {
        guard let bridge = qaBridge else { return }
        DispatchQueue.main.async {
            // Not while the app is in the background: there is nothing on screen worth having,
            // and a render then is wasted battery.
            guard UIApplication.shared.applicationState != .background else {
                bridge.qaCaptureFailed()
                return
            }
            QaScreenshot.capture(scaleFactor: CGFloat(scale), rules: bridge.qaMaskRules) { result in
                guard let result else {
                    bridge.qaCaptureFailed()
                    return
                }
                bridge.qaRecordScreenshot(
                    image: result.jpeg,
                    contentType: "image/jpeg",
                    width: result.width,
                    height: result.height,
                    scale: Float(result.scale),
                    screen: nil,
                    note: nil,
                    kind: kind
                )
            }
        }
    }

    /// The notice before an automatic recording. Only an explicit OK starts it.
    public func qaRecordingNoticeRequested(_ message: String) {
        guard let bridge = qaBridge else { return }
        DispatchQueue.main.async {
            QaMenu.presentRecordingNotice(message) { accepted in
                bridge.qaAcknowledgeNotice(accepted)
            }
        }
    }
}
