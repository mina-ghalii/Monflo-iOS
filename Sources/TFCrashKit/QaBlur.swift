import UIKit

/// Blurs regions of a screenshot beyond recovery. Mirrors `QaBlur` on Android.
///
/// A blur filter can be undone, because every pixel is still in there, spread out. This one throws
/// the pixels away: the picture is reduced to one averaged, rounded colour per
/// `QaPixelMaskRules.blurCell` square, and those few colours are stretched back over the region.
/// What is left is where something was and roughly what colour it had.
enum QaBlur {

    /// `context` is the renderer's own (points, origin top left), `scale` its pixels per point.
    static func blur(_ regions: [CGRect], in context: CGContext, bounds: CGRect, scale: CGFloat) {
        guard !regions.isEmpty else { return }
        context.saveGState()
        defer { context.restoreGState() }
        let cells = context.makeImage().flatMap {
            averaged($0, halvings: QaPixelMaskRules.blurHalvings(pixelsPerPoint: scale))
        }
        context.clip(to: regions)
        // An opaque ground first: no original pixel may show through a soft edge, and if the
        // picture could not be averaged this is all that is drawn.
        context.setFillColor(QaPixelMaskRules.fillColor.cgColor)
        context.fill(bounds)
        guard let cells else { return }
        context.interpolationQuality = .medium
        UIImage(cgImage: cells).draw(in: bounds)
        context.setFillColor(QaPixelMaskRules.fillColor.withAlphaComponent(0.14).cgColor)
        context.fill(bounds)
    }

    /// One pixel per 2^`halvings` square. Halving with bilinear sampling averages each 2x2.
    static func averaged(_ source: CGImage, halvings: Int) -> CGImage? {
        var current = source
        for step in 1...max(halvings, 1) {
            let width = max((current.width + 1) / 2, 1), height = max((current.height + 1) / 2, 1)
            guard let half = CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
            ) else { return nil }
            half.interpolationQuality = .low
            half.draw(current, in: CGRect(x: 0, y: 0, width: width, height: height))
            if step >= halvings, let data = half.data {
                let bytes = data.assumingMemoryBound(to: UInt8.self)
                for i in 0..<(width * height * 4) { bytes[i] &= 0xF8 }
            }
            guard let image = half.makeImage() else { return nil }
            current = image
        }
        return current
    }
}
