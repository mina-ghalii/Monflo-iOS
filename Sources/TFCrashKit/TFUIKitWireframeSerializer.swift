import UIKit
import WebKit

/// Walks a UIKit view tree into a redacted wireframe.
///
/// Runs on the main thread — UIKit is main-thread-only, there is no way around that — so it is
/// built to stay cheap: no rendering, no `drawHierarchy`, no image allocation, no layout pass.
/// It reads geometry and classifies types, nothing more. Depth and node count are capped so a
/// pathological hierarchy cannot stall a frame.
///
/// SwiftUI is covered for free: it renders into UIKit host views, so the walk sees real
/// `UILabel`/`UIImageView` leaves for most content. Views backed by `CAMetalLayer` or
/// `AVPlayerLayer` are classified `.opaque`, which is honest — we genuinely cannot see them.
public enum TFUIKitWireframeSerializer {

    private static let maxDepth = 40
    private static let maxNodes = 1500
    private static let maxTextLength = 128

    public struct Result {
        public let root: TFNode
        public let nodeCount: Int
        public let truncated: Bool
    }

    /// - Returns: nil when nothing may be captured from this view.
    public static func serialize(view: UIView, rules: TFRedactionRules) -> Result? {
        var state = WalkState(rules: rules, origin: view.bounds.origin)
        guard let root = walk(view, &state, depth: 0) else { return nil }
        return Result(root: root, nodeCount: state.nodeCount, truncated: state.truncated)
    }

    private struct WalkState {
        let rules: TFRedactionRules
        let origin: CGPoint
        var nodeCount = 0
        var truncated = false
    }

    private static func walk(_ view: UIView, _ state: inout WalkState, depth: Int) -> TFNode? {
        guard isVisible(view) else { return nil }
        guard depth <= maxDepth, state.nodeCount < maxNodes else {
            state.truncated = true
            return nil
        }
        state.nodeCount += 1

        let type = classify(view)
        let frame = view.superview?.convert(view.frame, to: view.window) ?? view.frame
        let label = labelOf(view)
        let content = contentOf(view, type: type, rules: state.rules, label: label)

        // A masked node is a wall. Descending into it could only surface what the mask hides.
        var children: [TFNode] = []
        if !content.masked, !(view is WKWebView) {
            children.reserveCapacity(view.subviews.count)
            for subview in view.subviews {
                if let child = walk(subview, &state, depth: depth + 1) {
                    children.append(child)
                }
            }
        }

        return TFNode(
            t: type,
            x: Float(frame.origin.x),
            y: Float(frame.origin.y),
            w: Float(frame.size.width),
            h: Float(frame.size.height),
            bg: view.backgroundColor.flatMap(hexString),
            fg: content.foregroundColor,
            r: Float(view.layer.cornerRadius),
            o: Float(view.alpha),
            m: content.masked,
            s: content.text,
            n: content.textLength,
            ts: content.textSize,
            id: label,
            c: children
        )
    }

    private struct Content {
        var masked: Bool
        var text: String?
        var textLength: Int?
        var textSize: Float?
        var foregroundColor: String?
    }

    private static func contentOf(
        _ view: UIView,
        type: TFNodeType,
        rules: TFRedactionRules,
        label: String?
    ) -> Content {
        switch type {
        case .web, .opaque:
            return Content(masked: true)

        case .image:
            return Content(masked: !rules.allowsImageContent())

        case .text, .input, .button:
            let (raw, size, color, isSecure, isInput) = textAttributes(of: view)
            // Never record a secure field's contents, and never its length either — the length
            // of a password or a PIN is itself information.
            let allowed = !isSecure && rules.allowsText(label: label, isUserInput: isInput)
            return Content(
                masked: !allowed,
                text: allowed ? raw.map { String($0.prefix(maxTextLength)) } : nil,
                textLength: isSecure ? nil : raw?.count,
                textSize: size,
                foregroundColor: color
            )

        default:
            return Content(masked: false)
        }
    }

    private static func textAttributes(
        of view: UIView
    ) -> (String?, Float?, String?, Bool, Bool) {
        if let label = view as? UILabel {
            return (
                label.text, Float(label.font.pointSize),
                label.textColor.flatMap(hexString), false, false
            )
        }
        if let field = view as? UITextField {
            return (
                field.text, field.font.map { Float($0.pointSize) },
                field.textColor.flatMap(hexString), field.isSecureTextEntry, true
            )
        }
        if let textView = view as? UITextView {
            return (
                textView.text, textView.font.map { Float($0.pointSize) },
                textView.textColor.flatMap(hexString), textView.isSecureTextEntry, true
            )
        }
        if let button = view as? UIButton {
            return (
                button.title(for: .normal),
                (button.titleLabel?.font.pointSize).map { Float($0) },
                button.titleLabel?.textColor.flatMap(hexString), false, false
            )
        }
        return (nil, nil, nil, false, false)
    }

    private static func classify(_ view: UIView) -> TFNodeType {
        if view is WKWebView { return .web }
        if view is UITextField || view is UITextView { return .input }
        if view is UIButton { return .button }
        if view is UISwitch { return .switch }
        if view is UIProgressView || view is UIActivityIndicatorView { return .progress }
        if view is UILabel { return .text }
        if view is UIImageView { return .image }
        if view is UITableView || view is UICollectionView || view is UIScrollView { return .list }

        // Layer-backed content we cannot introspect: Metal, video, camera preview, maps,
        // and the Flutter render surface.
        let layerClass = String(describing: type(of: view.layer))
        if layerClass.contains("Metal") || layerClass.contains("AVPlayer")
            || layerClass.contains("CaptureVideoPreview") || layerClass.contains("EAGL") {
            return .opaque
        }
        let viewClass = String(describing: type(of: view))
        if viewClass.contains("FlutterView") || viewClass.contains("MKMapView")
            || viewClass.contains("GMSMapView") || viewClass.contains("PreviewView") {
            return .opaque
        }

        return view.subviews.isEmpty ? .unknown : .container
    }

    /// Developer-assigned identity only.
    ///
    /// `accessibilityIdentifier` comes from source code, so it is safe to record.
    /// `accessibilityLabel` is deliberately **not** used: it routinely contains user data
    /// (a driver's name, a load number, a document title).
    private static func labelOf(_ view: UIView) -> String? {
        if let identifier = view.accessibilityIdentifier, !identifier.isEmpty {
            return identifier
        }
        return nil
    }

    private static func isVisible(_ view: UIView) -> Bool {
        !view.isHidden && view.alpha > 0.01 && view.bounds.width > 0 && view.bounds.height > 0
    }

    // MARK: - Pixel masking

    /// What a QA screenshot must paint over in `window`, in that window's coordinates.
    ///
    /// Geometry only, the same visibility and identity rules as the wireframe walk above, so a
    /// field the replay treats as an input is the field the screenshot blocks out. Flutter
    /// surfaces are reported separately: their widgets are invisible to a UIKit walk and need
    /// Dart's own answer. Main thread, immediately before the render, so both describe one frame.
    public static func pixelMaskRects(
        in window: UIView,
        rules: TFQaPixelMaskRules
    ) -> (masks: [CGRect], flutterSurfaces: [CGRect]) {
        var masks: [CGRect] = []
        var flutter: [CGRect] = []
        var visited = 0

        func visit(_ view: UIView, depth: Int) {
            guard isVisible(view), depth <= maxDepth else { return }
            visited += 1
            guard visited <= maxNodes * 2 else { return }

            let className = String(describing: type(of: view))
            if className.hasPrefix("FlutterView") {
                flutter.append(view.convert(view.bounds, to: window))
                return
            }

            let isInput = view is UITextField || ((view as? UITextView)?.isEditable ?? false)
            let isSecure = (view as? UITextField)?.isSecureTextEntry ?? false
                || (view as? UITextView)?.isSecureTextEntry ?? false
            if rules.shouldMask(
                classNames: classNames(of: view),
                identifiers: [labelOf(view)],
                isTextInput: isInput,
                isSecure: isSecure
            ) {
                // A masked view covers its children; nothing beneath it is left to find.
                masks.append(view.convert(view.bounds, to: window))
                return
            }
            for subview in view.subviews { visit(subview, depth: depth + 1) }
        }

        visit(window, depth: 0)
        return (masks, flutter)
    }

    /// The class and its superclasses, up to (not including) `UIView`.
    static func classNames(of view: UIView) -> [String] {
        var names: [String] = []
        var cls: AnyClass? = type(of: view)
        while let current = cls, current != UIView.self, names.count < 12 {
            // The bare type name: no module prefix, no mangling, no "#1 in …" context suffix.
            // The config names the class, not where it was declared.
            let described = String(describing: current)
            names.append(String(described.prefix { $0 != " " }))
            cls = class_getSuperclass(current)
        }
        return names
    }

    private static func hexString(_ color: UIColor) -> String? {
        var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
        guard color.getRed(&red, green: &green, blue: &blue, alpha: &alpha) else { return nil }
        let components = [red, green, blue, alpha].map { UInt8(max(0, min(1, $0)) * 255) }
        return "#" + components.map { String(format: "%02x", $0) }.joined()
    }
}
