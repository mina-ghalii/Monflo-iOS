import SwiftUI
import UIKit

public extension View {
    /// Hides this view from every Monflo capture: it is painted over in QA screenshots and video
    /// frames, drawn as a blank block in wireframes, and a tap inside it keeps no coordinates for
    /// product analytics heatmaps (the tap itself is still counted).
    ///
    /// The capture config's `maskedViews` names can't reach SwiftUI views, which have no `UIView`
    /// of their own to match by class or identifier. Mark them here instead:
    ///
    /// ```swift
    /// SignaturePad(strokes: $strokes)
    ///     .monfloMasked()
    /// ```
    ///
    /// Text fields and secure fields are masked regardless; they don't need it.
    func monfloMasked() -> some View {
        overlay(MonfloMaskMarker().allowsHitTesting(false))
    }

    /// Shows this view in screenshots and video even when the capture config hides all text and
    /// pictures (production's default). For what is the same for everyone: a title, a version.
    ///
    /// ```swift
    /// Text("Version \(version)")
    ///     .monfloUnmasked()
    /// ```
    ///
    /// Text fields, secure fields and anything `monfloMasked()` stay hidden. The area this view
    /// covers is what is shown, so don't put it under a view that must stay hidden without
    /// marking that one with `monfloMasked()`.
    func monfloUnmasked() -> some View {
        overlay(MonfloShowMarker().allowsHitTesting(false))
    }
}

/// What a screenshot or video frame may show of one UIKit view, decided in the app.
///
/// Both cover everything inside the view. `mask` wins over `unmask` wherever they meet, and what
/// someone types, a password, and a view named in the capture config stay hidden whatever `unmask`
/// says. SwiftUI has `monfloMasked()` and `monfloUnmasked()`. Main thread.
public enum MonfloMask {
    private nonisolated(unsafe) static let masked = NSHashTable<UIView>.weakObjects()
    private nonisolated(unsafe) static let unmasked = NSHashTable<UIView>.weakObjects()

    /// Always hides `view` and everything inside it.
    public static func mask(_ view: UIView) {
        unmasked.remove(view)
        masked.add(view)
    }

    /// Shows `view` and what is inside it, when nothing in it has to stay hidden.
    public static func unmask(_ view: UIView) {
        masked.remove(view)
        unmasked.add(view)
    }

    /// Back to what the capture config says.
    public static func reset(_ view: UIView) {
        masked.remove(view)
        unmasked.remove(view)
    }

    static func isMasked(_ view: UIView) -> Bool { masked.contains(view) }
    static func isUnmasked(_ view: UIView) -> Bool { unmasked.contains(view) }
}

/// The SwiftUI regions marked with `View.monfloMasked()`, and whether the host has declared it
/// marks every sensitive SwiftUI view.
public enum SwiftUIMasking {

    /// Set through `CrashIOS.setSwiftUIMasksMarked(_:)`. Until then a tap on a SwiftUI screen
    /// keeps no coordinates whenever the capture config has `maskedViews` entries, because those
    /// can't be matched against SwiftUI views and the SDK can't tell what they would have hidden.
    public nonisolated(unsafe) static var masksMarked = false

    /// Main thread only, like every caller: views register from `didMoveToWindow`, and the
    /// screenshot, wireframe and tap paths all run on the main thread.
    private nonisolated(unsafe) static let markers = NSHashTable<MonfloMaskView>.weakObjects()

    static func register(_ marker: MonfloMaskView) { markers.add(marker) }

    /// Every visible marked region in `window`, in that window's coordinates.
    public static func rects(in window: UIWindow?) -> [CGRect] {
        guard let window else { return [] }
        return markers.allObjects.compactMap { marker in
            guard marker.window === window, isVisible(marker) else { return nil }
            let rect = marker.convert(marker.bounds, to: window)
            return rect.width > 0 && rect.height > 0 ? rect : nil
        }
    }

    /// Whether `point` (in `window` coordinates) falls inside a marked region.
    public static func covers(_ point: CGPoint, in window: UIWindow?) -> Bool {
        rects(in: window).contains { $0.contains(point) }
    }

    /// The marker and every ancestor are shown: a marker on a screen pushed out of sight, or in a
    /// hidden tab, must not blank out the screen in front.
    private static func isVisible(_ view: UIView) -> Bool {
        var current: UIView? = view
        while let candidate = current {
            if candidate.isHidden || candidate.alpha <= 0.01 { return false }
            current = candidate.superview
        }
        return true
    }
}

/// A transparent, non-interactive `UIView` laid over the marked SwiftUI view, so UIKit-side
/// capture code has a real view with the marked view's frame to find.
final class MonfloMaskView: UIView {
    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        backgroundColor = .clear
        isAccessibilityElement = false
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil { SwiftUIMasking.register(self) }
    }
}

struct MonfloMaskMarker: UIViewRepresentable {
    func makeUIView(context: Context) -> MonfloMaskView { MonfloMaskView() }
    func updateUIView(_ uiView: MonfloMaskView, context: Context) {}
}

/// Laid over a view marked with `monfloUnmasked()`, like `MonfloMaskView`.
final class MonfloShowView: UIView {
    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        backgroundColor = .clear
        isAccessibilityElement = false
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }
}

struct MonfloShowMarker: UIViewRepresentable {
    func makeUIView(context: Context) -> MonfloShowView { MonfloShowView() }
    func updateUIView(_ uiView: MonfloShowView, context: Context) {}
}
