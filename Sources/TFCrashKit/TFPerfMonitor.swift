import Darwin
import Foundation
import ObjectiveC
import QuartzCore
import UIKit

/// The performance half of the shared core, as this package needs it.
///
/// Separate from `TFCrashCore` for the same reason `TFQaBridge` is: a host can adopt TFCrashKit
/// without it, and the bootstrap treats a missing bridge as "no performance monitoring". The
/// Kotlin-backed `TFKotlinCoreBridge` conforms, so `TFCrashBootstrap` finds it on its own.
///
/// Every method here only hands numbers to the shared aggregator. The rules — sampling, key caps,
/// path templating, denied hosts, windows — all live in the shared `TFPerformance`.
public protocol TFPerfBridge: AnyObject {
    /// `pending`, `active` or `off`.
    var perfState: String { get }
    /// Whether anything should be measured right now (pending or active).
    var perfIsCollecting: Bool { get }
    /// Share of requests to time inside a sampled session (`performance.networkSampleRate`).
    var perfNetworkSampleRate: Double { get }
    /// Per-request sampling decision. Call once per request, before it starts.
    func perfShouldMeasureRequest() -> Bool
    func perfRecordAppStart(cold: Bool, durationMs: Int64)
    /// A cold start from a layer the native one could not see (Flutter's first frame).
    func perfRecordColdStartIfMissing(durationMs: Int64)
    func perfMarkScreenStart(_ screen: String)
    func perfRecordScreenTtid(screen: String, durationMs: Int64)
    func perfRecordScreenTtfd(screen: String, durationMs: Int64)
    func perfReportFullyDrawn(_ screen: String)
    /// `screen` nil means "the current screen".
    func perfRecordFrames(screen: String?, total: Int64, slow: Int64, frozen: Int64, fromFlutter: Bool)
    func perfRecordHang(durationMs: Int64)
    /// `statusCode` 0 means a transport failure (no HTTP response).
    func perfRecordNetwork(method: String, url: String, statusCode: Int, durationMs: Int64)
    /// A request that wasn't timed (or was cancelled): counts this session's use of its endpoint,
    /// once per session. `url` is `scheme://host/path`, as for `perfRecordNetwork`.
    func perfNoteRequest(method: String, url: String)
}

extension TFPerfBridge {
    /// Bridges built before endpoint session counts simply don't count them.
    public func perfNoteRequest(method: String, url: String) {}
}

/// App starts, screen TTID, frames and hangs on iOS. Network timing is `TFPerfNetworkTracker`.
///
/// # What is measured, from → to
///
/// - **Cold start:** process start (`sysctl` `kinfo_proc.p_starttime`) → the first frame after
///   the first `didBecomeActive`. Not measured for a prewarmed launch (`ActivePrewarm`), a launch
///   into the background, or when the SDK was started after the app was already active.
/// - **Warm start:** `willEnterForeground` → the first frame after the next `didBecomeActive`.
/// - **Screen TTID:** `viewDidLoad` → the first frame after the controller's first
///   `viewWillAppear`. UIKit containers and Flutter hosts are skipped (Flutter times its own
///   routes); names come from `TFScreenTracker`'s rules, so they match the breadcrumbs. A SwiftUI
///   screen is timed by `monfloScreen(_:)` instead, from its first `body` to its first frame:
///   SwiftUI's own hosting controllers (`NavigationStackHostingController<AnyView>`) name nothing.
/// - **First frame:** the `targetTimestamp` of the first `CADisplayLink` callback after the
///   triggering event — the presentation time of the frame committed in that run-loop turn.
/// - **Frames:** the same display link. A callback more than 1.5 × the frame budget after the
///   previous one means at least one vsync was missed (the frame took more than one budget):
///   slow. More than 700 ms: frozen (and slow).
/// - **Hangs:** `TFPerfHangWatchdog`.
///
/// # Cost
///
/// The display-link callback does a subtraction, two comparisons and three increments, and runs
/// only while the app is active and the session is collecting. Counts are handed to the shared
/// core every ~2 s from a background queue.
public final class TFPerfMonitor: NSObject {

    public static let shared = TFPerfMonitor()

    nonisolated(unsafe) static weak var bridge: TFPerfBridge?

    private static let frozenSeconds: CFTimeInterval = 0.7
    private static let flushEverySeconds: CFTimeInterval = 2
    private static let maxStartupSeconds: TimeInterval = 60

    private let workQueue = DispatchQueue(label: "io.github.minaghalii.tfcrash.perf", qos: .utility)
    private let watchdog = TFPerfHangWatchdog()

    // Main-thread state.
    private var started = false
    private var displayLink: CADisplayLink?
    private var lastTimestamp: CFTimeInterval = 0
    private var lastFlush: CFTimeInterval = 0
    private var total: Int64 = 0
    private var slow: Int64 = 0
    private var frozen: Int64 = 0
    private var collecting = false
    private var frameWaiters: [(CFTimeInterval) -> Void] = []
    private var coldStartPending = false
    private var processStart: Date?
    private var warmStartBegan: CFTimeInterval?
    private var firstActivationSeen = false

    /// Starts measuring. Main thread; call at launch, before the app becomes active. Idempotent.
    public func start(bridge: TFPerfBridge, measureNetwork: Bool = true) {
        dispatchPrecondition(condition: .onQueue(.main))
        Self.bridge = bridge
        guard !started else { return }
        started = true
        collecting = bridge.perfIsCollecting

        processStart = TFProcessInfo.startDate()
        let prewarmed = ProcessInfo.processInfo.environment["ActivePrewarm"] == "1"
        // Inside a SwiftUI `App.init` the application says "active" before it has launched at all.
        // With no scene connected yet, this is a launch in progress.
        let launching = UIApplication.shared.connectedScenes.isEmpty
        let state: UIApplication.State =
            launching && UIApplication.shared.applicationState == .active ? .inactive : UIApplication.shared.applicationState
        // Started late (already active) or in the background: the first frame either already
        // happened or is not a launch the user is waiting for.
        coldStartPending = processStart != nil && !prewarmed && state == .inactive
        Self.coldStartEligible = coldStartPending

        installScreenHooks()
        if measureNetwork { TFPerfNetworkTracker.install() }

        let link = CADisplayLink(target: TFWeakTarget(self), selector: #selector(TFWeakTarget.tick(_:)))
        link.isPaused = true
        link.add(to: .main, forMode: .common)
        displayLink = link

        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(willEnterForeground),
                           name: UIApplication.willEnterForegroundNotification, object: nil)
        center.addObserver(self, selector: #selector(didBecomeActive),
                           name: UIApplication.didBecomeActiveNotification, object: nil)
        center.addObserver(self, selector: #selector(willResignActive),
                           name: UIApplication.willResignActiveNotification, object: nil)
        center.addObserver(self, selector: #selector(didEnterBackground),
                           name: UIApplication.didEnterBackgroundNotification, object: nil)

        if state == .active { didBecomeActive() }
    }

    public func stop() {
        NotificationCenter.default.removeObserver(self)
        displayLink?.invalidate()
        displayLink = nil
        watchdog.setForeground(false)
        started = false
    }

    /// Marks `screen` as fully drawn (`screen_ttfd`). Any thread.
    public static func reportFullyDrawn(_ screen: String) {
        bridge?.perfReportFullyDrawn(screen)
    }

    /// Whether this launch is one a cold start can be measured for. Read by the Flutter plugin.
    public nonisolated(unsafe) static var coldStartEligible = false

    /// Milliseconds since process start, for the Flutter plugin's first-frame fallback; nil when
    /// the launch is not a measurable cold start.
    public static func millisecondsSinceProcessStart() -> Int64? {
        guard coldStartEligible, let start = TFProcessInfo.startDate() else { return nil }
        return Int64(Date().timeIntervalSince(start) * 1000)
    }

    // MARK: - Lifecycle

    @objc private func willEnterForeground() {
        // At launch the first activation is the cold start's; only later ones are warm starts.
        if firstActivationSeen { warmStartBegan = CACurrentMediaTime() }
    }

    @objc private func didBecomeActive() {
        collecting = Self.bridge?.perfIsCollecting ?? false
        lastTimestamp = 0
        watchdog.setForeground(true)

        if !firstActivationSeen {
            firstActivationSeen = true
            if coldStartPending, let start = processStart {
                coldStartPending = false
                onNextFrame { target in
                    let presented = Date().addingTimeInterval(max(0, target - CACurrentMediaTime()))
                    let seconds = presented.timeIntervalSince(start)
                    guard seconds >= 0, seconds <= Self.maxStartupSeconds else { return }
                    Self.bridge?.perfRecordAppStart(cold: true, durationMs: Int64(seconds * 1000))
                }
            }
        } else if let began = warmStartBegan {
            warmStartBegan = nil
            onNextFrame { target in
                Self.bridge?.perfRecordAppStart(cold: false, durationMs: Int64(max(0, target - began) * 1000))
            }
        }
        updateLinkPaused()
    }

    @objc private func willResignActive() {
        // Synchronously, so these frames land in the window the background is about to close.
        flushFrames(sync: true)
    }

    @objc private func didEnterBackground() {
        watchdog.setForeground(false)
        lastTimestamp = 0
        displayLink?.isPaused = true
    }

    // MARK: - Frames

    /// Runs `block` with the target timestamp of the next display-link callback. Main thread.
    func onNextFrame(_ block: @escaping (CFTimeInterval) -> Void) {
        frameWaiters.append(block)
        displayLink?.isPaused = false
    }

    fileprivate func tick(_ link: CADisplayLink) {
        let now = link.timestamp
        if collecting {
            if lastTimestamp > 0 {
                let classification = Self.classify(duration: now - lastTimestamp, budget: link.targetTimestamp - now)
                total += 1
                if classification.slow { slow += 1 }
                if classification.frozen { frozen += 1 }
            }
            lastTimestamp = now
            if now - lastFlush >= Self.flushEverySeconds {
                lastFlush = now
                flushFrames(sync: false)
                collecting = Self.bridge?.perfIsCollecting ?? false
            }
        }
        if !frameWaiters.isEmpty {
            let waiters = frameWaiters
            frameWaiters = []
            let target = link.targetTimestamp
            waiters.forEach { $0(target) }
        }
        if !collecting && frameWaiters.isEmpty { link.isPaused = true }
    }

    /// Slow when a callback arrives more than 1.5 budgets after the previous one: display-link
    /// timestamps are vsync-quantised, so that means at least one frame was missed.
    static func classify(duration: CFTimeInterval, budget: CFTimeInterval) -> (slow: Bool, frozen: Bool) {
        let frameBudget = budget > 0 ? budget : 1.0 / 60.0
        let frozen = duration > frozenSeconds
        return (frozen || duration > frameBudget * 1.5, frozen)
    }

    private func flushFrames(sync: Bool) {
        guard total > 0, let bridge = Self.bridge else { return }
        let (t, s, f) = (total, slow, frozen)
        total = 0
        slow = 0
        frozen = 0
        if sync {
            bridge.perfRecordFrames(screen: nil, total: t, slow: s, frozen: f, fromFlutter: false)
        } else {
            workQueue.async { [weak bridge] in
                bridge?.perfRecordFrames(screen: nil, total: t, slow: s, frozen: f, fromFlutter: false)
            }
        }
    }

    private func updateLinkPaused() {
        displayLink?.isPaused = !(collecting || !frameWaiters.isEmpty)
    }

    // MARK: - Screen TTID

    private nonisolated(unsafe) static var hooksInstalled = false
    private nonisolated(unsafe) static var loadStartKey: UInt8 = 0

    private func installScreenHooks() {
        guard !Self.hooksInstalled else { return }
        Self.hooksInstalled = true
        Self.exchange(#selector(UIViewController.viewDidLoad), #selector(UIViewController.tf_perf_viewDidLoad))
        Self.exchange(#selector(UIViewController.viewWillAppear(_:)),
                      #selector(UIViewController.tf_perf_viewWillAppear(_:)))
    }

    private static func exchange(_ original: Selector, _ replacement: Selector) {
        guard let a = class_getInstanceMethod(UIViewController.self, original),
              let b = class_getInstanceMethod(UIViewController.self, replacement) else { return }
        method_exchangeImplementations(a, b)
    }

    /// The name TTID is filed under, or nil for a controller that is not a screen of its own.
    static func ttidScreenName(for controller: UIViewController) -> String? {
        if TFScreenTracker.isFlutterHost(controller) { return nil }
        // A generic SwiftUI host is the same class for every screen. An app's own subclass is a name.
        if TFScreenTracker.isSwiftUIHost(controller), String(describing: type(of: controller)).contains("<") {
            return nil
        }
        return TFScreenTracker.resolveScreenName(
            className: String(describing: type(of: controller)),
            isFlutterHost: false,
            flutterRoute: nil
        )
    }

    static func controllerDidLoad(_ controller: UIViewController) {
        // Asked rather than cached: the root controller loads before the first activation, and the
        // shared core may have started after this monitor did.
        guard shared.started, let bridge, bridge.perfIsCollecting,
              let name = ttidScreenName(for: controller) else { return }
        objc_setAssociatedObject(controller, &loadStartKey, NSNumber(value: CACurrentMediaTime()),
                                 .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        bridge.perfMarkScreenStart(name)
    }

    /// A `monfloScreen` body is being evaluated for the first time: its load starts here. Main thread.
    static func swiftUIScreenBegan(_ name: String) -> CFTimeInterval? {
        guard shared.started, let bridge, bridge.perfIsCollecting else { return nil }
        bridge.perfMarkScreenStart(name)
        return CACurrentMediaTime()
    }

    /// The same screen appeared: its next frame is its first.
    static func swiftUIScreenAppeared(_ name: String, began: CFTimeInterval) {
        shared.onNextFrame { target in
            bridge?.perfRecordScreenTtid(screen: name, durationMs: Int64(max(0, target - began) * 1000))
        }
    }

    static func controllerWillAppear(_ controller: UIViewController) {
        guard let start = objc_getAssociatedObject(controller, &loadStartKey) as? NSNumber else { return }
        // First appearance only: a controller shown again is not being created.
        objc_setAssociatedObject(controller, &loadStartKey, nil, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        guard let name = ttidScreenName(for: controller) else { return }
        let began = start.doubleValue
        shared.onNextFrame { target in
            bridge?.perfRecordScreenTtid(screen: name, durationMs: Int64(max(0, target - began) * 1000))
        }
    }
}

extension UIViewController {
    /// After the exchange this selector holds UIKit's implementation; this is not recursion.
    @objc func tf_perf_viewDidLoad() {
        tf_perf_viewDidLoad()
        TFPerfMonitor.controllerDidLoad(self)
    }

    @objc func tf_perf_viewWillAppear(_ animated: Bool) {
        tf_perf_viewWillAppear(animated)
        TFPerfMonitor.controllerWillAppear(self)
    }
}

/// `CADisplayLink` retains its target; this breaks the cycle.
private final class TFWeakTarget: NSObject {
    weak var monitor: TFPerfMonitor?
    init(_ monitor: TFPerfMonitor) { self.monitor = monitor }
    @objc func tick(_ link: CADisplayLink) {
        guard let monitor else { link.invalidate(); return }
        monitor.tick(link)
    }
}

// MARK: - Process information

enum TFProcessInfo {
    /// When this process started, from the kernel. Wall clock.
    static func startDate() -> Date? {
        guard let info = kinfo() else { return nil }
        let tv = info.kp_proc.p_un.__p_starttime
        guard tv.tv_sec > 0 else { return nil }
        return Date(timeIntervalSince1970: TimeInterval(tv.tv_sec) + TimeInterval(tv.tv_usec) / 1_000_000)
    }

    /// A breakpoint is not a hang.
    static func isDebuggerAttached() -> Bool {
        guard let info = kinfo() else { return false }
        return (info.kp_proc.p_flag & P_TRACED) != 0
    }

    private static func kinfo() -> kinfo_proc? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        let result = mib.withUnsafeMutableBufferPointer {
            sysctl($0.baseAddress, u_int($0.count), &info, &size, nil, 0)
        }
        return result == 0 ? info : nil
    }
}

// MARK: - Hangs

/// Detects main-thread hangs of 250 ms or more.
///
/// A background thread posts a block to the main queue every 50 ms while the app is active and
/// measures how long it waited to run; 250 ms or more is a hang of that length. A hang that began
/// just after the last ping is under-reported by at most that interval. The main-thread
/// cost is one timestamp read and a semaphore signal. Feeds the `hang` histogram only — never a
/// crash event, so it cannot duplicate MetricKit's hang or the watchdog-termination path.
final class TFPerfHangWatchdog {
    private static let thresholdSeconds: CFTimeInterval = 0.25
    private static let intervalSeconds: TimeInterval = 0.05

    private let condition = NSCondition()
    private var foreground = false
    private var thread: Thread?

    func setForeground(_ value: Bool) {
        condition.lock()
        foreground = value
        if value && thread == nil {
            let thread = Thread { [weak self] in self?.run() }
            thread.name = "tf-perf-watchdog"
            thread.qualityOfService = .utility
            self.thread = thread
            thread.start()
        }
        condition.broadcast()
        condition.unlock()
    }

    private final class Answer: @unchecked Sendable {
        var at: CFTimeInterval = 0
    }

    private func run() {
        while true {
            condition.lock()
            while !foreground { condition.wait() }
            condition.unlock()

            guard let bridge = TFPerfMonitor.bridge, bridge.perfIsCollecting else {
                Thread.sleep(forTimeInterval: 5)
                continue
            }

            let answer = Answer()
            let done = DispatchSemaphore(value: 0)
            let posted = CACurrentMediaTime()
            DispatchQueue.main.async {
                answer.at = CACurrentMediaTime()
                done.signal()
            }
            done.wait()

            let delay = answer.at - posted
            if delay >= Self.thresholdSeconds && !TFProcessInfo.isDebuggerAttached() {
                bridge.perfRecordHang(durationMs: Int64(delay * 1000))
            }
            Thread.sleep(forTimeInterval: Self.intervalSeconds)
        }
    }
}
