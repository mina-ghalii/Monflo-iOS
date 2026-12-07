import ObjectiveC
import UIKit

/// Reports the current screen by swizzling `UIViewController.viewDidAppear`.
///
/// # Why this exists, and why it is not optional in practice
///
/// The redaction policy's screen denylist is what keeps the scanner, signature pad and document
/// viewer out of the replay. It matches on the screen name reported to the core — so if nothing
/// reports a name, the denylist matches nothing and silently protects nothing.
///
/// Android gets this for free from `ActivityLifecycleCallbacks`. UIKit has no equivalent
/// notification, so either the host calls `setCurrentScreen` in every `viewDidAppear` (which will
/// be forgotten exactly once, on the screen that matters), or the SDK swizzles. The core also
/// fails closed — it refuses to capture when a denylist is configured but no screen is known —
/// so forgetting this costs you capture, not privacy.
///
/// # Why swizzling is acceptable here but not for `sendEvent`
///
/// `TFTouchObserver` deliberately avoids swizzling `UIApplication.sendEvent`: that method is
/// heavily contended (Firebase, analytics, A/B frameworks all reach for it) and conflicts there
/// are intermittent and awful. `viewDidAppear` is a different proposition — per-class, uncontended
/// in this app, and the standard mechanism every analytics SDK already uses. The exchange is
/// installed once and always calls through to the original.
public enum TFScreenTracker {

    private nonisolated(unsafe) static var isInstalled = false
    private nonisolated(unsafe) static weak var core: TFCrashCore?

    /// Names that should never be reported as screens.
    ///
    /// UIKit's own container controllers appear constantly and would overwrite the real screen
    /// name a moment after it was set — which would defeat the denylist just as thoroughly as
    /// reporting nothing.
    private static let ignoredClassPrefixes = [
        "UI", "_UI", "UINavigationController", "UITabBarController",
        "SwiftUI.", "UIInputWindowController", "UICompatibilityInputViewController",
    ]

    /// Installs the hook. Idempotent, and safe to call before the core is started.
    public static func start(core: TFCrashCore) {
        self.core = core
        guard !isInstalled else { return }
        isInstalled = true

        guard let original = class_getInstanceMethod(
            UIViewController.self,
            #selector(UIViewController.viewDidAppear(_:))
        ), let replacement = class_getInstanceMethod(
            UIViewController.self,
            #selector(UIViewController.tf_crash_viewDidAppear(_:))
        ) else {
            NSLog("[TFCrash] could not install screen tracking; the redaction screen denylist will not match")
            isInstalled = false
            return
        }

        method_exchangeImplementations(original, replacement)
    }

    /// The route Flutter last reported, or nil before it has reported one.
    ///
    /// A Flutter module's navigation never creates a native view controller, so UIKit only ever
    /// sees the one container hosting it. Flutter's own route observer is the only source of a
    /// meaningful name; this remembers it so that the container reappearing does not overwrite it.
    private nonisolated(unsafe) static var flutterRoute: String?

    /// Called by the Flutter plugin whenever the Dart route observer reports a screen.
    public static func setFlutterRoute(_ name: String?) {
        flutterRoute = name
    }

    /// What to report for a controller that just appeared, or nil to report nothing.
    ///
    /// A Flutter host — the Flutter view controller itself, or any controller wrapping one as a
    /// child — reports the last Flutter route rather than its class name. Before Flutter has
    /// reported anything it falls back to the class name, so the screen denylist still has
    /// something to match.
    static func resolveScreenName(
        className: String,
        isFlutterHost: Bool,
        flutterRoute: String?
    ) -> String? {
        if isFlutterHost, let flutterRoute { return flutterRoute }
        guard !ignoredClassPrefixes.contains(where: className.hasPrefix) else { return nil }
        return className
    }

    /// Whether [controller] is, or directly contains, a Flutter view controller.
    ///
    /// Matched by class name through the superclass chain because this package cannot import
    /// Flutter, and so that an app subclass of `FlutterViewController` still counts.
    static func isFlutterHost(_ controller: UIViewController) -> Bool {
        func isFlutter(_ cls: AnyClass?) -> Bool {
            var current = cls
            while let c = current {
                if NSStringFromClass(c).hasSuffix("FlutterViewController") { return true }
                current = class_getSuperclass(c)
            }
            return false
        }
        return isFlutter(type(of: controller))
            || controller.children.contains { isFlutter(type(of: $0)) }
    }

    /// Called from the swizzled implementation.
    static func report(_ controller: UIViewController) {
        guard let core, core.isStarted else { return }

        guard let name = resolveScreenName(
            className: String(describing: type(of: controller)),
            isFlutterHost: isFlutterHost(controller),
            flutterRoute: flutterRoute
        ) else { return }

        core.setCurrentScreen(name)
    }
}

private extension UIViewController {
    /// After the exchange this selector holds the *original* implementation, so calling it here
    /// runs UIKit's, not ours. It looks like recursion and is not.
    @objc func tf_crash_viewDidAppear(_ animated: Bool) {
        tf_crash_viewDidAppear(animated)
        TFScreenTracker.report(self)
    }
}
