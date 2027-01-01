import AVFoundation
import MapKit
import UIKit
import WebKit

/// Which views and layers show text or a picture, for a config that hides those.
///
/// Geometry and types only, never a pixel. Anything that has drawn something this can't name
/// counts as both text and picture, so a new kind of view is hidden until someone unmasks it.
enum SoftMask {
    enum Kind { case nothing, whole, solid }

    static func of(_ view: UIView, rules: QaPixelMaskRules) -> Kind {
        switch view {
        case is WKWebView:
            return .solid // A page can hold an input the walk can't find.
        case let label as UILabel:
            guard rules.hidesText, !(label.text ?? "").isEmpty else { return .nothing }
            return kind(forTextOf: label.font.pointSize)
        case let text as UITextView:
            guard rules.hidesText, text.hasText else { return .nothing }
            return kind(forTextOf: text.font?.pointSize ?? 0)
        case let picture as UIImageView:
            guard rules.hidesImages, let image = picture.image ?? picture.animationImages?.first else { return .nothing }
            return isIcon(image) ? .nothing : .whole
        case is MKMapView:
            return .whole
        case is UISwitch, is UISlider, is UIStepper, is UIProgressView, is UIActivityIndicatorView, is UIPageControl:
            return .nothing
        default:
            break
        }
        if isSurface(view.layer) { return .whole }
        // A container that paints its own background is told apart from its content only by having
        // some; what sits inside it is looked at on its own.
        guard view.subviews.isEmpty else { return .nothing }
        return hasDrawn(view.layer) || overridesDraw(type(of: view)) ? .whole : .nothing
    }

    /// Layers `view` holds directly (not another view's) that show something.
    static func ownLayers(of view: UIView, rules: QaPixelMaskRules) -> [CALayer] {
        if view is UILabel || view is UITextView || view is UIImageView || view is UIControl && view.subviews.isEmpty == false {
            return []
        }
        var found: [CALayer] = []
        func visit(_ layer: CALayer, depth: Int) {
            guard !layer.isHidden, layer.opacity > 0.01, !(layer.delegate is UIView) else { return }
            if hasDrawn(layer) || isSurface(layer) || layer is CATextLayer || isDrawing(layer as? CAShapeLayer) || depth > 40 {
                found.append(layer)
                return
            }
            for child in layer.sublayers ?? [] { visit(child, depth: depth + 1) }
        }
        for layer in view.layer.sublayers ?? [] { visit(layer, depth: 0) }
        return found
    }

    private static func kind(forTextOf size: CGFloat) -> Kind {
        size > QaPixelMaskRules.maxBlurredTextSize ? .solid : .whole
    }

    /// SwiftUI draws text into a layer that does not say how big its letters are. One taller than
    /// two blur squares may hold letters large enough to survive the blur, so it gets a block.
    static func isTallText(_ layer: CALayer) -> Bool {
        let name = String(describing: type(of: layer))
        return (name.contains("Drawing") || name.contains("RBLayer"))
            && layer.bounds.height > QaPixelMaskRules.blurCell * 2
    }

    /// A symbol, a one-colour glyph, or a line: chrome, not content.
    static func isIcon(_ image: UIImage) -> Bool {
        image.isSymbolImage || image.renderingMode == .alwaysTemplate || min(image.size.width, image.size.height) <= 2
    }

    /// Something was drawn into this layer: its own `draw`, or an image set as its contents.
    private static func hasDrawn(_ layer: CALayer) -> Bool { layer.contents != nil }

    /// Content that comes from outside the layer tree: video, a camera, Metal, a mirrored layer.
    private static func isSurface(_ layer: CALayer) -> Bool {
        if layer is CAMetalLayer || layer is AVPlayerLayer || layer is AVCaptureVideoPreviewLayer
            || layer is AVSampleBufferDisplayLayer { return true }
        let name = String(describing: type(of: layer))
        return surfaceNames.contains { name.contains($0) }
    }

    private static let surfaceNames = ["EAGL", "Portal", "RBLayer", "LayerHost", "DrawingLayer"]

    /// A path with many points is a signature, a chart or outlined letters, not a rounded box.
    private static func isDrawing(_ shape: CAShapeLayer?) -> Bool {
        guard let path = shape?.path else { return false }
        var elements = 0
        path.applyWithBlock { _ in elements += 1 }
        return elements > 24
    }

    private nonisolated(unsafe) static var drawing: [ObjectIdentifier: Bool] = [:]

    /// Whether the app's own class overrides `draw(_:)`. It may not have drawn yet.
    private static func overridesDraw(_ type: UIView.Type) -> Bool {
        let key = ObjectIdentifier(type)
        if let known = drawing[key] { return known }
        let base = class_getInstanceMethod(UIView.self, #selector(UIView.draw(_:)))
        let own = class_getInstanceMethod(type, #selector(UIView.draw(_:)))
        let overrides = own != base
        drawing[key] = overrides
        return overrides
    }
}
