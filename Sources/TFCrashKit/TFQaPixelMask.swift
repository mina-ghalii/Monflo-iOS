import UIKit

/// Which views are painted over before a QA screenshot or video frame is encoded.
///
/// Mirrors `TFQaPixelMask` in the shared Kotlin core (this package has no Kotlin dependency);
/// the tests assert the same cases. Applies to **every** pixel capture, the tester's button
/// included:
///
///  - every text input (`UITextField`, editable `UITextView`) — always,
///  - every secure-entry field — always,
///  - every view whose class (or any superclass) or `accessibilityIdentifier` equals an entry
///    of the capture config's `maskedViews`, ignoring case and surrounding whitespace.
///
/// Exact matches, not substrings: `Field` matching every `*Field` would black out the whole
/// screen, and a useless screenshot is one testers route around by turning capture off.
public struct TFQaPixelMaskRules {

    private let entries: Set<String>

    public init(maskedViews: [String]) {
        entries = Set(
            maskedViews
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                .filter { !$0.isEmpty }
        )
    }

    public func matches(_ name: String?) -> Bool {
        guard let name else { return false }
        let normalised = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return !normalised.isEmpty && entries.contains(normalised)
    }

    public func shouldMask(
        classNames: [String],
        identifiers: [String?],
        isTextInput: Bool,
        isSecure: Bool
    ) -> Bool {
        if isTextInput || isSecure { return true }
        if entries.isEmpty { return false }
        return classNames.contains(where: matches) || identifiers.contains(where: matches)
    }

    /// Opaque, neutral `#1F2328`. Reads as "deliberately hidden" rather than "failed to load".
    public static let fillColor = UIColor(red: 0x1F / 255, green: 0x23 / 255, blue: 0x28 / 255, alpha: 1)

    /// View rectangles → image rectangles: scaled, expanded outwards to whole pixels (rounding
    /// inwards would leave a sliver of a signature at the edge), clipped to the image, empties
    /// dropped. Mirrors `TFQaPixelMask.toImageRects`.
    public static func imageRects(_ rects: [CGRect], scale: CGFloat, imageSize: CGSize) -> [CGRect] {
        guard scale > 0, imageSize.width > 0, imageSize.height > 0 else { return [] }
        return rects.compactMap { rect in
            guard rect.width > 0, rect.height > 0 else { return nil }
            let left = min(max(floor(rect.minX * scale), 0), imageSize.width)
            let top = min(max(floor(rect.minY * scale), 0), imageSize.height)
            let right = min(max(ceil(rect.maxX * scale), 0), imageSize.width)
            let bottom = min(max(ceil(rect.maxY * scale), 0), imageSize.height)
            let out = CGRect(x: left, y: top, width: right - left, height: bottom - top)
            return out.width > 0 && out.height > 0 ? out : nil
        }
    }
}

/// The QA menu's colours and copy rules. Mirrors `TFQaMenuStyle` in the shared Kotlin core; the
/// tests assert the same numbers.
public enum TFQaMenuStyle {
    public static let sheetRowHeight: CGFloat = 48

    public static let surface = UIColor(red: 0x14 / 255, green: 0x17 / 255, blue: 0x1C / 255, alpha: 1)
    public static let sheetSurface = UIColor(red: 0x1C / 255, green: 0x20 / 255, blue: 0x27 / 255, alpha: 1)
    public static let onSurface = UIColor.white
    public static let onSurfaceMuted = UIColor(red: 0xAE / 255, green: 0xB4 / 255, blue: 0xBE / 255, alpha: 1)
    public static let recordAccent = UIColor(red: 0xFF / 255, green: 0x8A / 255, blue: 0x7E / 255, alpha: 1)

    /// `mm:ss`, minutes not capped at 59.
    public static func formatElapsed(ms: Int64) -> String {
        let total = max(ms, 0) / 1000
        return String(format: "%02lld:%02lld", total / 60, total % 60)
    }
}
