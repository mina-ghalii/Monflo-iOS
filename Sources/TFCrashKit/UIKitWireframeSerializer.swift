import UIKit
import WebKit

/// Walks a UIKit view tree into a redacted wireframe.
///
/// Runs on the main thread — UIKit is main-thread-only, there is no way around that — so it is
/// built to stay cheap: no rendering, no `drawHierarchy`, no image allocation, no layout pass.
/// It reads geometry and classifies types, nothing more. Depth and node count are capped so a
/// pathological hierarchy cannot stall a frame.
///
/// SwiftUI draws text, images and most controls inside one hosting view, with no `UIView` per
/// element, so a plain view walk sees a single blank box. The walk therefore also reads the
/// Core Animation layers SwiftUI draws into (see `swiftUINodes`): text, images and filled shapes,
/// with their frames, colours and corner radii. SwiftUI text is always recorded as masked bars:
/// its words exist only as pixels. Views backed by `CAMetalLayer` or `AVPlayerLayer` are
/// classified `.opaque`, which is honest — we genuinely cannot see them.
public enum UIKitWireframeSerializer {

    private static let maxDepth = 40
    private static let maxNodes = 1500
    private static let maxTextLength = 128

    public struct Result {
        public let root: Node
        public let nodeCount: Int
        public let truncated: Bool
    }

    /// - Returns: nil when nothing may be captured from this view.
    public static func serialize(view: UIView, rules: RedactionRules) -> Result? {
        var state = WalkState(rules: rules, origin: view.bounds.origin,
                              marked: SwiftUIMasking.rects(in: view.window ?? (view as? UIWindow)))
        guard let root = walk(view, &state, depth: 0) else { return nil }
        return Result(root: root, nodeCount: state.nodeCount, truncated: state.truncated)
    }

    private struct WalkState {
        let rules: RedactionRules
        let origin: CGPoint
        /// `View.monfloMasked()` regions, window coordinates: SwiftUI layers inside are dropped.
        let marked: [CGRect]
        var nodeCount = 0
        var truncated = false
    }

    private static func walk(_ view: UIView, _ state: inout WalkState, depth: Int) -> Node? {
        guard isVisible(view) else { return nil }
        guard depth <= maxDepth, state.nodeCount < maxNodes else {
            state.truncated = true
            return nil
        }
        state.nodeCount += 1

        var type = classify(view)
        let frame = view.superview?.convert(view.frame, to: view.window) ?? view.frame
        let label = labelOf(view)
        let content = contentOf(view, type: type, rules: state.rules, label: label)

        // A masked node is a wall. Descending into it could only surface what the mask hides.
        var children: [Node] = []
        if !content.masked, !(view is WKWebView), let window = view.window {
            // Drawn first: the view's UIKit subviews (text fields, scroll views) sit above it.
            children = swiftUINodes(of: view, in: window, &state)
            if !children.isEmpty, type == .unknown { type = .container }
        }
        if !content.masked, !(view is WKWebView) {
            children.reserveCapacity(children.count + view.subviews.count)
            for subview in view.subviews {
                if let child = walk(subview, &state, depth: depth + 1) {
                    children.append(child)
                }
            }
        }

        return Node(
            t: type,
            x: Float(frame.origin.x),
            y: Float(frame.origin.y),
            w: Float(frame.size.width),
            h: Float(frame.size.height),
            bg: view.backgroundColor.flatMap(hexString),
            fg: content.foregroundColor,
            r: cornerRadius(of: view.layer, in: frame),
            o: Float(view.alpha),
            m: content.masked,
            s: content.text,
            n: content.textLength,
            ts: content.textSize,
            id: label,
            c: children
        )
    }

    // MARK: - SwiftUI

    /// SwiftUI draws into Core Animation layers that belong to no `UIView`: text into
    /// `CGDrawingLayer`s, images into `ImageLayer`s, fills and button backgrounds into plain layers
    /// with a background colour. Their frames are the wireframe of a SwiftUI screen.
    ///
    /// SwiftUI's accessibility tree would also name roles, but it is built only while an
    /// assistive technology is running, so it is empty on almost every device. Layers are public
    /// to read and always there.
    static func isSwiftUILayer(_ layer: CALayer) -> Bool {
        guard let delegate = layer.delegate else { return false }
        return String(describing: type(of: delegate)).contains("SwiftUI")
    }

    /// The SwiftUI-drawn content of `view`, as wireframe nodes in `window` coordinates.
    ///
    /// Layers that back a `UIView` are skipped: the view walk reaches those views (a SwiftUI
    /// `TextField` is a real `UITextField`, a `ScrollView` a real `UIScrollView`).
    private static func swiftUINodes(of view: UIView, in window: UIView, _ state: inout WalkState) -> [Node] {
        var nodes: [Node] = []

        func visit(_ layer: CALayer, depth: Int) {
            for sublayer in layer.sublayers ?? [] {
                guard !(sublayer.delegate is UIView) else { continue }
                guard !sublayer.isHidden, sublayer.opacity > 0.01 else { continue }
                guard depth <= maxDepth, state.nodeCount < maxNodes else {
                    state.truncated = true
                    return
                }
                if isSwiftUILayer(sublayer), let node = node(for: sublayer, in: window, &state) {
                    nodes.append(node)
                }
                visit(sublayer, depth: depth + 1)
            }
        }

        visit(view.layer, depth: 0)
        return nodes
    }

    private static func node(for layer: CALayer, in window: UIView, _ state: inout WalkState) -> Node? {
        let frame = layer.convert(layer.bounds, to: window.layer)
        guard frame.width > 0, frame.height > 0 else { return nil }
        // Mostly inside a marked region: not recorded at all, not even its frame (a signature's
        // stroke layers would draw the signature). The marker's own blank node covers the area.
        guard !isMostlyMarked(frame, state.marked) else { return nil }

        let className = String(describing: type(of: layer))
        let fill = layer.backgroundColor ?? (layer as? CAShapeLayer)?.fillColor
        let background = fill.map { UIColor(cgColor: $0) }.flatMap(hexString)
        let type: NodeType
        var textSize: Float?
        var textLength: Int?
        if className.contains("Image") {
            type = .image
        } else if className.contains("Drawing"), layer.contents != nil {
            // Text, almost always. Its words are pixels in the layer and are never read; the
            // replay draws bars as wide as the text actually is.
            type = .text
            let size = max(8, min(Float(frame.height) / 1.25, 20))
            let lines = max(1, Int(Float(frame.height) / (size * 1.35)))
            textSize = size
            textLength = Int(Float(frame.width) / (size * 0.52)) * lines
        } else if background != nil {
            type = .container
        } else {
            return nil  // A grouping layer with nothing of its own to draw.
        }
        state.nodeCount += 1

        return Node(
            t: type,
            x: Float(frame.origin.x),
            y: Float(frame.origin.y),
            w: Float(frame.size.width),
            h: Float(frame.size.height),
            bg: type == .container ? background : nil,
            r: cornerRadius(of: layer, in: frame),
            o: layer.opacity,
            m: type == .text || (type == .image && !state.rules.allowsImageContent()),
            n: textLength,
            ts: textSize
        )
    }

    /// A capsule (iOS 26's tab bar, for one) answers "not a number", which JSON can't hold.
    static func cornerRadius(of layer: CALayer, in frame: CGRect) -> Float {
        let radius = layer.cornerRadius
        return Float(radius.isFinite ? radius : min(frame.width, frame.height) / 2)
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
        type: NodeType,
        rules: RedactionRules,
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

    /// At least half of `frame` lies inside one of `marked`.
    static func isMostlyMarked(_ frame: CGRect, _ marked: [CGRect]) -> Bool {
        let area = frame.width * frame.height
        guard area > 0 else { return false }
        return marked.contains { region in
            let overlap = region.intersection(frame)
            return !overlap.isNull && overlap.width * overlap.height >= area / 2
        }
    }

    private static func classify(_ view: UIView) -> NodeType {
        if view is WKWebView { return .web }
        if view is MonfloMaskView { return .opaque }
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

    /// Past these the walk stops looking and masks what it has not looked at. Far above any real
    /// screen; SwiftUI alone nests views deeper than the wireframe's own limit.
    private static let maxMaskDepth = 200
    private static let maxMaskNodes = 20_000

    /// What a QA screenshot must paint over in `window`, in that window's coordinates.
    ///
    /// Geometry only, the same identity rules as the wireframe walk above, so a field the replay
    /// treats as an input is the field the screenshot blocks out. Flutter surfaces are reported
    /// separately: their widgets are invisible to a UIKit walk and need Dart's own answer. Main
    /// thread, in the same turn as the render.
    ///
    /// Unlike the wireframe walk, every doubt here is settled by masking:
    /// - **Animations.** A view's frame is where its animation *ends*; the render draws where it is
    ///   *now*. Each rectangle covers both and everything between (see `coveringRect`).
    /// - **Fades.** A view fading out already reports alpha 0 while it is still on screen, so it
    ///   counts as visible until its layer is transparent too.
    /// - **Zero-sized containers** still draw their children, so the walk goes through them.
    /// - **A tree past the limits** is masked where the walk stopped.
    static func pixelMaskRects(
        in window: UIView,
        rules: QaPixelMaskRules,
        maxDepth: Int = maxMaskDepth,
        maxNodes: Int = maxMaskNodes
    ) -> (masks: [CGRect], soft: [CGRect], flutterSurfaces: [CGRect], movingFlutterSurfaces: [CGRect]) {
        var masks: [CGRect] = []
        var soft: [(rect: CGRect, host: UIView?, solid: Bool)] = []
        var shownAreas: [(rect: CGRect, host: UIView?)] = []
        var flutter: [CGRect] = []
        var movingFlutter: [CGRect] = []
        var visited = 0

        func mask(_ view: UIView) {
            let rect = coveringRect(of: view, in: window)
            if rect.width > 0, rect.height > 0 { masks.append(rect) }
        }

        func soften(_ rect: CGRect, _ host: UIView?, solid: Bool = false) {
            if rect.width > 0, rect.height > 0 { soft.append((rect, host, solid)) }
        }

        func visit(_ view: UIView, depth: Int, inShown: Bool, host: UIView?) {
            guard isDrawn(view) else { return }
            visited += 1
            guard visited <= maxNodes else {
                if visited == maxNodes + 1 { masks.append(window.bounds) }
                return
            }

            let className = String(describing: type(of: view))
            if className.hasPrefix("FlutterView") {
                let rect = coveringRect(of: view, in: window)
                guard rect.width > 0, rect.height > 0 else { return }
                // Dart answers in the surface's own coordinates, which a moving surface has no
                // single place for: it is masked whole until it settles.
                if rect == view.convert(view.bounds, to: window) {
                    flutter.append(rect)
                } else {
                    movingFlutter.append(rect)
                }
                return
            }

            if view is MonfloShowView {
                shownAreas.append((view.convert(view.bounds, to: window), host))
                return
            }
            if view is MonfloMaskView || MonfloMask.isMasked(view) {
                mask(view)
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
                mask(view)
                return
            }
            let shown = inShown || MonfloMask.isUnmasked(view)
            let host = className.contains("HostingView") ? view : host
            if !shown, rules.hidesContent {
                switch SoftMask.of(view, rules: rules) {
                case .solid:
                    mask(view)
                    return
                case .whole:
                    soften(coveringRect(of: view, in: window), host)
                case .nothing:
                    break
                }
                for layer in SoftMask.ownLayers(of: view, rules: rules) {
                    soften(coveringRect(of: layer, in: window), host, solid: SoftMask.isTallText(layer))
                }
            }
            guard depth < maxDepth else {
                if !view.subviews.isEmpty { mask(view) }
                return
            }
            for subview in view.subviews { visit(subview, depth: depth + 1, inShown: shown, host: host) }
        }

        visit(window, depth: 0, inShown: false, host: nil)
        // SwiftUI has no view of its own to mark: what is drawn inside a `monfloUnmasked()` area
        // of the same SwiftUI screen is shown.
        let hidden = soft.filter { item in
            !shownAreas.contains { $0.host === item.host && $0.rect.insetBy(dx: -1, dy: -1).contains(item.rect) }
        }
        masks += hidden.filter(\.solid).map(\.rect)
        return (masks, hidden.filter { !$0.solid }.map(\.rect), flutter, movingFlutter)
    }

    /// Where `view` is, was a moment ago and is going, as one rectangle in `window`.
    static func coveringRect(of view: UIView, in window: UIView) -> CGRect {
        let settled = view.convert(view.bounds, to: window)
        guard let shown = view.layer.presentation(), let root = window.layer.presentation() else {
            return settled
        }
        return coveringRect(settled: settled, shown: shown.convert(shown.bounds, to: root))
    }

    static func coveringRect(of layer: CALayer, in window: UIView) -> CGRect {
        let settled = layer.convert(layer.bounds, to: window.layer)
        guard let shown = layer.presentation(), let root = window.layer.presentation() else { return settled }
        return coveringRect(settled: settled, shown: shown.convert(shown.bounds, to: root))
    }

    /// Both rectangles and the path between them; exactly `settled` when nothing moves (layer
    /// geometry comes back a rounding error apart).
    static func coveringRect(settled: CGRect, shown: CGRect) -> CGRect {
        guard shown.minX.isFinite, shown.minY.isFinite, shown.width.isFinite, shown.height.isFinite else {
            return settled
        }
        let still = abs(shown.minX - settled.minX) < 0.5 && abs(shown.minY - settled.minY) < 0.5
            && abs(shown.maxX - settled.maxX) < 0.5 && abs(shown.maxY - settled.maxY) < 0.5
        return still ? settled : settled.union(shown)
    }

    /// Whether any of `view` can be in the picture, its current animation included.
    private static func isDrawn(_ view: UIView) -> Bool {
        guard !view.isHidden else { return false }
        return view.alpha > 0.01 || CGFloat(view.layer.presentation()?.opacity ?? 0) > 0.01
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
