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
/// `TouchObserver` deliberately avoids swizzling `UIApplication.sendEvent`: that method is
/// heavily contended (Firebase, analytics, A/B frameworks all reach for it) and conflicts there
/// are intermittent and awful. `viewDidAppear` is a different proposition — per-class, uncontended
/// in this app, and the standard mechanism every analytics SDK already uses. The exchange is
/// installed once and always calls through to the original.
public enum ScreenTracker {

    private nonisolated(unsafe) static var isInstalled = false
    private nonisolated(unsafe) static weak var core: CrashCore?

    /// Names that should never be reported as screens.
    ///
    /// UIKit's own container controllers appear constantly and would overwrite the real screen
    /// name a moment after it was set — which would defeat the denylist just as thoroughly as
    /// reporting nothing.
    private static let ignoredClassPrefixes = [
        "UI", "_UI", "UINavigationController", "UITabBarController",
        "SwiftUI.", "UIInputWindowController", "UICompatibilityInputViewController",
    ]

    /// The SDK's own controllers. The QA menu's overlay appears in a window of its own over the
    /// app; reporting it would put a fake screen between two real ones in breadcrumbs, screen
    /// keys and product analytics paths. Exact names, not a `TF` prefix: host apps use it too.
    private static let ignoredClassNames: Set<String> = ["QaOverlayViewController"]

    /// Installs the hook. Idempotent, and safe to call before the core is started.
    public static func start(core: CrashCore) {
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
            KitLog.write("Monflo [TFCrash] ERROR could not install screen tracking; the redaction screen denylist will not match")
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
        guard !ignoredClassPrefixes.contains(where: className.hasPrefix),
              !ignoredClassNames.contains(className) else { return nil }
        return className
    }

    /// A keyboard or text-effects window, or the SDK's QA overlay.
    static func isOverlayWindow(_ window: UIWindow?) -> Bool {
        guard let window else { return false }
        return window is QaOverlayWindow || UsageTapInfo.isKeyboardWindow(window)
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

    /// Whether SwiftUI declares the class itself, like the controllers behind `NavigationView` and
    /// `TabView`. Their names say nothing about the app; its own subclasses keep theirs.
    static func isSwiftUIsOwn(_ type: AnyClass) -> Bool {
        String(reflecting: type).hasPrefix("SwiftUI")
    }

    /// Called from the swizzled implementation.
    static func report(_ controller: UIViewController) {
        guard let core, core.isStarted else { return }
        // The keyboard's controllers (`TUIEmojiSearchInputViewController`, …) and the QA overlay
        // appear in windows of their own above the app: they are never the app's screen.
        guard !isOverlayWindow(controller.viewIfLoaded?.window) else { return }

        let flutterHost = isFlutterHost(controller)
        let fallback = isSwiftUIsOwn(type(of: controller)) ? nil : resolveScreenName(
            className: String(describing: type(of: controller)),
            isFlutterHost: flutterHost,
            flutterRoute: flutterRoute
        )
        let name: String?
        if !flutterHost && isSwiftUIHost(controller) {
            // A `monfloScreen` name wins over the hosting controller; without one, the rule above
            // stands exactly as before (a generic `UIHostingController<…>` reports nothing).
            name = explicitLock.tfLocked { explicit.hostingAppeared(fallback: fallback) }
        } else {
            guard let fallback else { return }
            name = explicitLock.tfLocked { explicit.hostAppeared(fallback) }
        }
        guard let name else { return }
        core.setCurrentScreen(name)
    }

    // MARK: - Explicit names (`View.monfloScreen`)

    private nonisolated(unsafe) static var explicit = ScreenNameStack()
    private static let explicitLock = NSLock()

    /// Pushes a SwiftUI screen name; returns the token to pop it with. Blank names push nothing.
    static func pushExplicit(_ name: String) -> Int {
        let clean = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(200))
        guard !clean.isEmpty else { return 0 }
        let (token, current) = explicitLock.tfLocked { () -> (Int, String?) in
            let token = explicit.push(clean)
            return (token, explicit.current)
        }
        reportExplicit(current)
        return token
    }

    static func popExplicit(_ token: Int) {
        guard token > 0 else { return }
        let current: String?? = explicitLock.tfLocked {
            explicit.pop(token) ? .some(explicit.current) : .none
        }
        // Nothing to restore: keep the last name, so a denylist keeps matching the screen that was
        // last shown (fails closed).
        if case .some(let name) = current { reportExplicit(name) }
    }

    private static func reportExplicit(_ name: String?) {
        guard let name, let core, core.isStarted else { return }
        core.setCurrentScreen(name)
    }

    /// Whether [controller] is a SwiftUI hosting controller (`UIHostingController`, a subclass of
    /// it, or SwiftUI's own internal hosting controllers such as the navigation stack's).
    static func isSwiftUIHost(_ controller: UIViewController) -> Bool {
        var current: AnyClass? = type(of: controller)
        while let cls = current, cls != UIViewController.self {
            let name = NSStringFromClass(cls)
            if name.contains("HostingController") || name.hasPrefix("_TtGC7SwiftUI") || name.hasPrefix("_TtC7SwiftUI")
                || name.hasPrefix("SwiftUI.") {
                return true
            }
            current = class_getSuperclass(cls)
        }
        return false
    }

    static func resetExplicitForTesting() {
        explicitLock.tfLocked { explicit = ScreenNameStack() }
    }
}

private extension UIViewController {
    /// After the exchange this selector holds the *original* implementation, so calling it here
    /// runs UIKit's, not ours. It looks like recursion and is not.
    @objc func tf_crash_viewDidAppear(_ animated: Bool) {
        tf_crash_viewDidAppear(animated)
        ScreenTracker.report(self)
    }
}

private extension NSLock {
    /// `NSLocking.withLock` needs iOS 16; this package supports 14.
    func tfLocked<T>(_ body: () -> T) -> T {
        lock()
        defer { unlock() }
        return body()
    }
}
