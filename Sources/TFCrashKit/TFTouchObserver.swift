import UIKit

/// Observes taps and turns them into breadcrumbs and wireframe frames.
///
/// Uses a `UIGestureRecognizer` on each window rather than swizzling `UIApplication.sendEvent`.
/// Swizzling that method works, but it is a shared resource — Firebase, analytics SDKs and
/// A/B-testing frameworks all reach for it, and the resulting conflicts are intermittent and
/// awful to debug. A recognizer with `cancelsTouchesInView = false` and
/// `delaysTouchesEnded = false` observes without participating: it cannot swallow a touch, cannot
/// delay one, and cannot change what the app receives.
public final class TFTouchObserver: NSObject {

    private weak var core: TFCrashCore?
    private weak var qaBridge: TFQaBridge?
    private var observedWindows = NSHashTable<UIWindow>.weakObjects()

    public init(core: TFCrashCore, qaBridge: TFQaBridge? = nil) {
        self.core = core
        self.qaBridge = qaBridge
        super.init()
    }

    /// Starts observing. Windows are attached as they become key, so windows created later —
    /// alerts, sheets, a secondary scene — are covered too.
    public func start() {
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(windowBecameKey(_:)),
            name: UIWindow.didBecomeKeyNotification,
            object: nil
        )
        UIApplication.shared.windows.forEach(attach(to:))
    }

    public func stop() {
        NotificationCenter.default.removeObserver(self)
    }

    @objc private func windowBecameKey(_ note: Notification) {
        guard let window = note.object as? UIWindow else { return }
        attach(to: window)
    }

    private func attach(to window: UIWindow) {
        // Never observe our own overlay: a tap on the bubble is not a step in anyone's repro,
        // and capturing a frame of it would put the QA menu in the replay.
        guard !(window is TFQaOverlayWindow) else { return }
        guard !observedWindows.contains(window) else { return }
        observedWindows.add(window)

        let recognizer = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
        recognizer.cancelsTouchesInView = false
        recognizer.delaysTouchesBegan = false
        recognizer.delaysTouchesEnded = false
        recognizer.requiresExclusiveTouchType = false
        recognizer.delegate = self
        window.addGestureRecognizer(recognizer)
    }

    @objc private func handleTap(_ recognizer: UITapGestureRecognizer) {
        guard let core, core.isStarted, let window = recognizer.view as? UIWindow else { return }

        let location = recognizer.location(in: window)
        let target = window.hitTest(location, with: nil)
        let targetLabel = identifier(for: target)

        let touch = TFTouch(
            x: Float(location.x),
            y: Float(location.y),
            target: targetLabel
        )
        reportUsageTap(location: location, target: target, window: window)
        let sequence = captureFrame(window: window, trigger: .tap, touch: touch)
        core.leaveTapBreadcrumb(target: targetLabel, frameSequence: sequence)

        // The repro-steps timeline. Same tap, same element identity, different consumer — a
        // developer reading a bug report rather than a crash.
        if let qaBridge, qaBridge.qaIsRecording {
            qaBridge.qaRecordStep(
                kind: "tap",
                screen: nil,
                target: targetLabel,
                details: nil,
                frameSequence: sequence ?? -1
            )
        }
    }

    /// Captures a frame for the given window. Returns the sequence if one was produced.
    @discardableResult
    public func captureFrame(
        window: UIWindow,
        trigger: TFKitCaptureTrigger,
        touch: TFTouch?
    ) -> Int64? {
        guard let core else { return nil }

        // A QA recording wants a frame for every tap regardless of the crash path's sampling and
        // throttling — those exist to keep a rolling buffer cheap on a driver's phone all day,
        // and a recording a tester started deliberately is neither all day nor unattended.
        if let qaBridge, qaBridge.qaIsRecording, qaBridge.qaCapturesFrames {
            captureQaFrame(window: window, trigger: trigger, touch: touch, bridge: qaBridge)
        }

        guard let sequence = core.beginFrameCapture(trigger: trigger) else { return nil }

        var submitted = false
        defer {
            // submitFrame releases the in-flight guard itself; every other path must release it
            // here, or capture stops silently for the rest of the session.
            if !submitted { core.abandonFrame() }
        }

        let startedAt = DispatchTime.now().uptimeNanoseconds
        guard let result = TFUIKitWireframeSerializer.serialize(
            view: window,
            rules: core.activeRedactionRules()
        ) else {
            return nil
        }
        let costMs = Int64((DispatchTime.now().uptimeNanoseconds - startedAt) / 1_000_000)

        core.submitFrame(
            sequence: sequence,
            root: result.root,
            trigger: trigger,
            width: Float(window.bounds.width),
            height: Float(window.bounds.height),
            density: Float(window.screen.scale),
            orientation: window.bounds.width > window.bounds.height ? "landscape" : "portrait",
            touch: touch,
            captureCostMs: costMs
        )
        submitted = true
        return sequence
    }

    /// Serializes a frame for the QA recording.
    ///
    /// Deliberately a second walk rather than a shared one with the crash path: the crash path
    /// may decline to capture (sampling, throttle, consent) and the QA path may not, and making
    /// one call site serve both would mean the QA recording silently inherits crash-path
    /// sampling. The cost is one extra tree walk per tap, only while a tester is recording.
    private func captureQaFrame(
        window: UIWindow,
        trigger: TFKitCaptureTrigger,
        touch: TFTouch?,
        bridge: TFQaBridge
    ) {
        guard let result = TFUIKitWireframeSerializer.serialize(
            view: window,
            rules: core?.activeRedactionRules() ?? .strict
        ) else { return }

        bridge.qaRecordFrame(
            root: result.root,
            trigger: trigger,
            width: Float(window.bounds.width),
            height: Float(window.bounds.height),
            density: Float(window.screen.scale),
            orientation: window.bounds.width > window.bounds.height ? "landscape" : "portrait",
            touch: touch
        )
    }

    /// Hands the tap to product analytics (docs/PRODUCT_ANALYTICS_PLAN.md §3.3).
    ///
    /// The element is the nearest `accessibilityIdentifier` only — never a class-name fallback,
    /// which would turn every unlabelled view into a key. Coordinates are dropped on text inputs,
    /// secure fields, `maskedViews` matches, `monfloMasked()` regions, keyboard windows, and
    /// Flutter surfaces Dart doesn't cover. Dead tap = nothing on the path takes taps; unknown
    /// inside SwiftUI and Flutter.
    private func reportUsageTap(location: CGPoint, target: UIView?, window: UIWindow) {
        guard let usage = core as? TFUsageBridge, usage.usageIsCollecting else { return }
        let info = TFUsageTapInfo.inspect(
            target,
            window: window,
            maskedViews: qaBridge?.qaMaskedViews ?? [],
            inMarkedRegion: TFSwiftUIMasking.covers(location, in: window),
            swiftUIMasksMarked: TFSwiftUIMasking.masksMarked
        )
        if info.flutter && usage.usageFlutterReportsTaps { return }
        let size = window.bounds.size
        guard size.width > 0, size.height > 0 else { return }
        usage.usageRecordTap(
            elementId: accessibilityIdentifier(for: target),
            x: Float(location.x),
            y: Float(location.y),
            normalizedX: Float(location.x / size.width),
            normalizedY: Float(location.y / size.height),
            landscape: size.width > size.height,
            coordinatesAllowed: !info.sensitive && !info.flutter,
            interactive: info.interactive
        )
    }

    private func accessibilityIdentifier(for view: UIView?) -> String? {
        var current = view
        while let candidate = current {
            if let identifier = candidate.accessibilityIdentifier, !identifier.isEmpty { return identifier }
            current = candidate.superview
        }
        return nil
    }

    /// Walks up from the hit view to the nearest ancestor with an accessibility identifier.
    ///
    /// Identifiers come from source code. `accessibilityLabel` and the view's own text are
    /// deliberately not used as a fallback — both routinely contain user data.
    private func identifier(for view: UIView?) -> String? {
        var current = view
        while let candidate = current {
            if let identifier = candidate.accessibilityIdentifier, !identifier.isEmpty {
                return identifier
            }
            current = candidate.superview
        }
        return view.map { String(describing: type(of: $0)) }
    }
}

extension TFTouchObserver: UIGestureRecognizerDelegate {
    /// Never take priority over the app's own gestures, and never block them.
    public func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer
    ) -> Bool {
        true
    }

    public func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRequireFailureOf other: UIGestureRecognizer
    ) -> Bool {
        false
    }
}
