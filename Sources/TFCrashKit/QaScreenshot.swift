import UIKit

/// Real, pixel screenshots — the one place in this SDK that reads the screen.
///
/// # Why this exists at all
///
/// The crash path has no pixel code path by design, because a frame captured automatically on a
/// Transflo screen is a bill of lading captured automatically. This one is reached from exactly
/// two places, both inside a QA recording: the tester's **Take screenshot** button, and an
/// `auto` / `video` request from the shared core, which only ever issues one when the capture
/// config is internal and asks for pixels. Production never gets one — the shared
/// `CapturePolicy` refuses it, and refuses the resulting image again if one arrives anyway.
///
/// # Masking happens before encoding
///
/// Text inputs, secure fields and every `maskedViews` match are filled with an opaque block, and
/// the rest of the text and pictures blurred when the config says so (`QaBlur`), **inside the render**, before the image exists as a bitmap anyone else can read, let alone
/// as a JPEG. The rectangles come from a geometry-only walk
/// (`UIKitWireframeSerializer.pixelMaskRects`) taken in the same main-thread turn, once before
/// the windows are drawn and once after: an animation moves on while they are, and each mask covers
/// both places and the path between.
///
/// A `FlutterView`'s widgets are invisible to that walk. When one is on screen the Flutter plugin
/// is asked for its rectangles; if it does not answer in time, or no plugin is installed, **the
/// whole Flutter surface is masked**. Failing closed costs a tester one useless screenshot;
/// failing open costs someone's typed password.
///
/// # What it cannot capture
///
/// `drawHierarchy(in:afterScreenUpdates:)` renders through the app's own layer tree, so
/// anything the GPU composites outside it comes back blank: `AVPlayerLayer` with protected
/// content is one example that stays a limitation to state, not a bug to chase.
///
/// `CAMetalLayer` — which is exactly how a `FlutterView` renders — is a different case:
/// Apple's own docs for this method say a Metal- or GL-backed layer is only included when
/// `afterScreenUpdates` is `true`, so that is what is passed.
///
/// # Threads
///
/// The walk and the render run on the main thread (UIKit requires it); JPEG encoding does not.
public enum QaScreenshot {

    public struct Result {
        public let jpeg: Data
        public let width: Int
        public let height: Int
        public let scale: CGFloat
        /// How many regions were painted over.
        public let maskedRegions: Int
    }

    /// Supplies Dart-side mask rectangles for an embedded `FlutterView`. Set by the Flutter
    /// plugin. Called on the main thread; must call back exactly once with rectangles in the
    /// Flutter view's logical pixels (= points), or nil to mask the whole surface.
    public nonisolated(unsafe) static var flutterMaskProvider:
        ((@escaping (QaMasks?) -> Void) -> Void)?

    private static let providerTimeout: TimeInterval = 0.4
    private static let encodeQueue = DispatchQueue(label: "io.github.minaghalii.tfcrash.qa.encode", qos: .utility)

    /// Captures every visible window except our own overlays, masked.
    ///
    /// `scaleFactor` multiplies the normal screenshot size (0.5 for a video frame). Call on the
    /// main thread; `completion` runs on a background queue, with nil when nothing could be
    /// captured.
    @MainActor
    public static func capture(
        scaleFactor: CGFloat = 1,
        rules: QaPixelMaskRules,
        maxDimension: CGFloat = 1_400,
        quality: CGFloat = 0.7,
        completion: @escaping (Result?) -> Void
    ) {
        let windows = visibleWindows()
        guard let reference = windows.last,
              reference.bounds.width > 0, reference.bounds.height > 0 else {
            completion(nil)
            return
        }

        let (nativeMasks, flutterSurfaces) = maskRects(in: windows, rules: rules)
        let wholeSurfaces = nativeMasks + QaMasks(solid: flutterSurfaces)
        let finish: (QaMasks) -> Void = { masks in
            guard let image = render(
                windows: windows, reference: reference, rules: rules, masks: masks, asked: flutterSurfaces,
                scaleFactor: scaleFactor, maxDimension: maxDimension
            ) else {
                completion(nil)
                return
            }
            encodeQueue.async {
                guard let jpeg = image.image.jpegData(compressionQuality: quality) else {
                    completion(nil)
                    return
                }
                completion(Result(
                    jpeg: jpeg,
                    width: Int(reference.bounds.width),
                    height: Int(reference.bounds.height),
                    scale: image.scale,
                    maskedRegions: image.regions
                ))
            }
        }

        guard !flutterSurfaces.isEmpty else {
            finish(nativeMasks)
            return
        }
        guard let provider = flutterMaskProvider else {
            finish(wholeSurfaces)
            return
        }

        // One answer only: whichever of the reply and the timeout lands first.
        var answered = false
        DispatchQueue.main.asyncAfter(deadline: .now() + providerTimeout) {
            guard !answered else { return }
            answered = true
            finish(wholeSurfaces)
        }
        provider { dartMasks in
            DispatchQueue.main.async {
                guard !answered else { return }
                answered = true
                guard let dartMasks, let surface = flutterSurfaces.first else {
                    finish(wholeSurfaces)
                    return
                }
                let placed = dartMasks.offsetBy(dx: surface.minX, dy: surface.minY).styled(rules)
                // Any further Flutter surface had nobody to answer for it.
                finish(nativeMasks + placed + QaMasks(solid: Array(flutterSurfaces.dropFirst())))
            }
        }
    }

    /// Mask rectangles across every window, in screen coordinates.
    @MainActor
    private static func maskRects(
        in windows: [UIWindow],
        rules: QaPixelMaskRules
    ) -> (QaMasks, [CGRect]) {
        var masks = QaMasks()
        var flutter: [CGRect] = []
        for window in windows {
            let found = UIKitWireframeSerializer.pixelMaskRects(in: window, rules: rules)
            let origin = window.frame.origin
            let own = QaMasks(solid: found.masks + found.movingFlutterSurfaces, soft: found.soft)
            masks = masks + own.offsetBy(dx: origin.x, dy: origin.y).styled(rules)
            flutter += found.flutterSurfaces.map { $0.offsetBy(dx: origin.x, dy: origin.y) }
        }
        return (masks, flutter)
    }

    /// Draws the windows and fills the masks, in one render pass. Main thread.
    @MainActor
    private static func render(
        windows: [UIWindow],
        reference: UIWindow,
        rules: QaPixelMaskRules,
        masks: QaMasks,
        asked: [CGRect],
        scaleFactor: CGFloat,
        maxDimension: CGFloat
    ) -> (image: UIImage, scale: CGFloat, regions: Int)? {
        // Windows may have been torn down while a Flutter answer was awaited.
        guard !reference.isHidden, reference.windowScene != nil else { return nil }
        let bounds = reference.bounds
        guard bounds.width > 0, bounds.height > 0 else { return nil }

        // Downscale to a sane upper bound rather than the device's native @3x. A 1290×2796
        // capture is four times the bytes of a 1400-tall one and is no easier to read in a
        // ticket, and every one of those bytes crosses a connection someone pays for.
        let scale = min(1, maxDimension / max(bounds.width, bounds.height))
            * min(max(scaleFactor, 0.1), 1)

        let format = UIGraphicsImageRendererFormat.default()
        format.scale = scale
        format.opaque = true

        // Read again here: waiting for Dart's answer may have taken several frames.
        let (before, surfaces) = maskRects(in: windows, rules: rules)
        // A Flutter surface that came up meanwhile is one nobody answered for.
        let unanswered = surfaces.filter { !asked.contains($0) }
        var regions = 0
        let renderer = UIGraphicsImageRenderer(bounds: bounds, format: format)
        let image = renderer.image { context in
            UIColor.systemBackground.setFill()
            context.fill(bounds)
            for window in windows {
                // `afterScreenUpdates: true` — required to pull in CAMetalLayer/CAEAGLLayer
                // content (a FlutterView, in practice).
                window.drawHierarchy(in: window.frame, afterScreenUpdates: true)
            }
            // The masks, inside the same render: the unmasked image never exists outside it.
            let after = maskRects(in: windows, rules: rules).0
            let solid = pixelAligned(
                sweptMasks(masks.solid, before.solid, after.solid) + unanswered, scale: scale, size: bounds.size
            )
            let soft = pixelAligned(
                sweptMasks(masks.soft, before.soft, after.soft), scale: scale, size: bounds.size
            )
            QaPixelMaskRules.fillColor.setFill()
            for region in solid { context.fill(region) }
            // Blurred after the blocks are down, so nothing typed can bleed into the blur around it.
            QaBlur.blur(soft, in: context.cgContext, bounds: bounds, scale: scale)
            QaPixelMaskRules.fillColor.setFill()
            for region in solid { context.fill(region) }
            regions = solid.count + soft.count
        }
        return (image, scale, regions)
    }

    /// Points in, points out, grown outwards to the image's own pixels. A video frame has fewer
    /// pixels than points, and a mask ending inside one would leave it half unmasked.
    static func pixelAligned(_ masks: [CGRect], scale: CGFloat, size: CGSize) -> [CGRect] {
        let image = CGSize(width: ceil(size.width * scale), height: ceil(size.height * scale))
        return QaPixelMaskRules.imageRects(masks, scale: scale, imageSize: image).map {
            CGRect(
                x: $0.minX / scale, y: $0.minY / scale, width: $0.width / scale, height: $0.height / scale
            )
        }
    }

    /// The masks read around a render. When both reads found the same regions, each pair becomes
    /// one rectangle covering the path between them; otherwise every rectangle read is kept.
    static func sweptMasks(_ asked: [CGRect], _ before: [CGRect], _ after: [CGRect]) -> [CGRect] {
        if asked == before, before == after { return asked }
        let swept = before.count == after.count ? zip(before, after).map { $0.union($1) } : before + after
        return asked + swept
    }

    /// Windows worth drawing, back to front.
    ///
    /// The QA overlays are excluded: a screenshot with the QA menu in it documents
    /// the SDK rather than the bug.
    @MainActor
    private static func visibleWindows() -> [UIWindow] {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .filter { $0.activationState == .foregroundActive || $0.activationState == .foregroundInactive }
            .flatMap(\.windows)
            .filter(isCapturable)
            .sorted { $0.windowLevel.rawValue < $1.windowLevel.rawValue }
    }

    /// Shown, and not one of ours or the keyboard's.
    ///
    /// The keyboard windows matter beyond privacy (keystroke pop-ups): once any keyboard has been
    /// shown, iOS keeps a full-screen `UITextEffectsWindow` above the app, and `drawHierarchy`
    /// renders it as opaque black. Drawing it painted every later screenshot solid black.
    static func isCapturable(_ window: UIWindow) -> Bool {
        !(window is QaOverlayWindow) && !UsageTapInfo.isKeyboardWindow(window)
            && !window.isHidden && window.alpha > 0.01
    }
}
