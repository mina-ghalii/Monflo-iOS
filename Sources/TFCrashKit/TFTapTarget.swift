import UIKit

/// Names what a tap landed on, for the breadcrumb and the repro steps.
///
/// An `accessibilityIdentifier` names it exactly and always wins. Without one the class name is
/// used only when it is the app's own; Apple's are private and say nothing (`CellHostingView`), so
/// those become what they are on screen: "List row 3", "Button", "SwiftUI view".
///
/// Never text: `accessibilityLabel`, titles and values routinely contain user data.
enum TFTapTarget {

    static func name(for view: UIView?) -> String? {
        guard let view else { return nil }
        var current: UIView? = view
        while let candidate = current {
            if let identifier = candidate.accessibilityIdentifier, !identifier.isEmpty { return identifier }
            current = candidate.superview
        }

        var swiftUI = false
        current = view
        while let candidate = current, !(candidate is UIWindow) {
            if let name = role(of: candidate) { return name }
            let name = className(of: candidate)
            if isTheApps(candidate), !name.contains("Hosting") { return name }
            swiftUI = swiftUI || name.contains("HostingView") || name.contains("SwiftUI")
            current = candidate.superview
        }
        // Without the generic arguments, which for SwiftUI are a page of private type names.
        return swiftUI ? "SwiftUI view" : className(of: view)
    }

    private static func role(of view: UIView) -> String? {
        switch view {
        case is UISwitch: return "Switch"
        case is UISlider: return "Slider"
        case is UIStepper: return "Stepper"
        case is UISegmentedControl: return "Segmented control"
        case is UIDatePicker: return "Date picker"
        case is UITextField: return "Text field"
        case let text as UITextView where text.isEditable: return "Text view"
        case is UITabBar: return "Tab bar"
        case is UINavigationBar: return "Navigation bar"
        case is UIToolbar: return "Toolbar"
        case is UIButton where !isTheApps(view): return "Button"
        case let cell as UITableViewCell:
            return row(enclosing(UITableView.self, of: cell)?.indexPath(for: cell))
        case let cell as UICollectionViewCell:
            return row(enclosing(UICollectionView.self, of: cell)?.indexPath(for: cell))
        default: return nil
        }
    }

    private static func row(_ path: IndexPath?) -> String {
        guard let path, path.count >= 2 else { return "List row" }
        return path.section == 0 ? "List row \(path.item + 1)" : "List row \(path.item + 1), section \(path.section + 1)"
    }

    private static func enclosing<T: UIView>(_ type: T.Type, of view: UIView) -> T? {
        var current = view.superview
        while let candidate = current {
            if let match = candidate as? T { return match }
            current = candidate.superview
        }
        return nil
    }

    private static func isTheApps(_ view: UIView) -> Bool {
        let path = Bundle(for: type(of: view)).bundlePath
        return path.hasPrefix(Bundle.main.bundlePath)
    }

    private static func className(of view: UIView) -> String {
        String(String(describing: type(of: view)).prefix { $0 != "<" })
    }
}
