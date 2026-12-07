import UIKit

/// The product analytics half of the core, implemented by the Kotlin bridge
/// (docs/PRODUCT_ANALYTICS_PLAN.md).
///
/// Thin on purpose: sampling, consent, the screen denylist, caps, rage taps and funnels all live
/// in the shared `TFUsage`. This side only says what was tapped and whether its coordinates may
/// be kept.
public protocol TFUsageBridge: AnyObject {
    /// Whether taps should be reported right now.
    var usageIsCollecting: Bool { get }
    /// True once the Flutter layer reports its own taps; native then skips Flutter surfaces.
    var usageFlutterReportsTaps: Bool { get }
    /// Whether tap coordinates and elements are wanted (`analytics.heatmaps`).
    var usageHeatmapsEnabled: Bool { get }
    /// Called by the Flutter plugin when Dart starts reporting its own taps.
    func usageSetFlutterReportsTaps(_ value: Bool)
    /// `Monflo.track`: a product event name matching `^[a-z][a-z0-9_]{1,47}$`.
    func usageTrack(_ name: String)
    /// One tap. `interactive` nil means "cannot tell" and is never counted as a dead tap.
    func usageRecordTap(
        elementId: String?,
        x: Float,
        y: Float,
        normalizedX: Float,
        normalizedY: Float,
        landscape: Bool,
        coordinatesAllowed: Bool,
        interactive: Bool?
    )
}

/// What a tap landed on, for product analytics. Pure UIKit inspection, unit-testable.
public struct TFUsageTapInfo: Equatable {
    /// The view under the touch has text input, secure entry, a `maskedViews` match, or is in a
    /// keyboard window: keep no coordinates (the element is still counted).
    public let sensitive: Bool
    /// Something on the path takes taps; nil inside SwiftUI or Flutter, where UIKit can't tell.
    public let interactive: Bool?
    /// The touch landed on a Flutter surface.
    public let flutter: Bool

    /// Walks up from `view`. Cheap: one pass over the ancestors of the hit view.
    ///
    /// - `inMarkedRegion`: the touch is inside a `View.monfloMasked()` region.
    /// - `swiftUIMasksMarked`: the host declared it marks its sensitive SwiftUI views
    ///   (`TFCrashIOS.setSwiftUIMasksMarked(true)`), so a SwiftUI surface no longer fails closed.
    public static func inspect(
        _ view: UIView?,
        window: UIWindow?,
        maskedViews: [String],
        inMarkedRegion: Bool = false,
        swiftUIMasksMarked: Bool = false
    ) -> TFUsageTapInfo {
        let rules = TFQaPixelMaskRules(maskedViews: maskedViews)
        var sensitive = inMarkedRegion || (window.map(isKeyboardWindow) ?? false)
        var interactive = false
        var opaque = false
        var flutter = false

        var current = view
        while let candidate = current {
            let className = String(describing: type(of: candidate))
            if className.hasPrefix("Flutter") {
                flutter = true
                opaque = true
            }
            if className.hasPrefix("SwiftUI.") || className.hasPrefix("_UIHosting") || className.contains("HostingView") {
                opaque = true
            }

            let isTextInput = candidate is UITextField || ((candidate as? UITextView)?.isEditable ?? false)
            let isSecure = (candidate as? UITextField)?.isSecureTextEntry ?? false
            if rules.shouldMask(
                classNames: classNames(of: candidate),
                identifiers: [candidate.accessibilityIdentifier],
                isTextInput: isTextInput,
                isSecure: isSecure
            ) {
                sensitive = true
            }

            if isTextInput ||
                ((candidate as? UIControl)?.isEnabled ?? false) ||
                candidate is UITableViewCell ||
                candidate is UICollectionViewCell ||
                (candidate.gestureRecognizers ?? []).contains(where: isTapRecognizer) {
                interactive = true
            }
            current = candidate.superview
        }
        // A `maskedViews` entry can't be matched against SwiftUI views, which have no UIView of
        // their own: fail closed and keep no coordinates on a hosted SwiftUI surface, unless the
        // host declared that it marks those views with `monfloMasked()` instead.
        if opaque && !flutter && !maskedViews.isEmpty && !swiftUIMasksMarked { sensitive = true }
        // Inside SwiftUI or Flutter a "no" from UIKit means nothing: report "can't tell".
        return TFUsageTapInfo(
            sensitive: sensitive,
            interactive: interactive ? true : (opaque ? nil : false),
            flutter: flutter
        )
    }

    private static func isTapRecognizer(_ recognizer: UIGestureRecognizer) -> Bool {
        guard recognizer.isEnabled, !(recognizer.delegate is TFTouchObserver) else { return false }
        return recognizer is UITapGestureRecognizer || recognizer is UILongPressGestureRecognizer
    }

    /// The keyboard and text-effects windows. Taps there are typing.
    static func isKeyboardWindow(_ window: UIWindow) -> Bool {
        let name = String(describing: type(of: window))
        return name.contains("Keyboard") || name.contains("TextEffects")
    }

    private static func classNames(of view: UIView) -> [String] {
        var names: [String] = []
        var cls: AnyClass? = type(of: view)
        while let current = cls, current != UIView.self, names.count < 12 {
            names.append(String(describing: current))
            cls = class_getSuperclass(current)
        }
        return names
    }
}
