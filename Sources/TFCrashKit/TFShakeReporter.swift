import ObjectiveC
import UIKit

/// The shake gesture on iOS, and the "Report a problem" dialog it opens.
///
/// A shake is the SDK's only way in; nothing floats over the host's UI. On a device where QA mode
/// is available it opens the QA menu (`TFQaMenu`: record a session, or report a problem). For
/// everyone else it opens the report dialog: describe the problem, Send.
///
/// Uses the system's own shake gesture (`motionEnded(.motionShake)`), not the accelerometer, so
/// there is no sensor to run and no motion permission. The gesture reaches the key window when no
/// responder before it handles it; `UIWindow.motionEnded` is extended once, and always calls the
/// original, so an app's own shake handling keeps working.
///
/// Whether a shake does anything is the server's decision, read through the bridge at the moment
/// of the shake (`qaUserReportsEnabled`): with shake to report off — the default, and the state
/// with no server config at all — a shake is ignored. The report window is frozen *before* the
/// dialog appears (`qaBeginUserReport`), so the time spent typing is not what gets sent.
@MainActor
public final class TFShakeReporter {

    public static let shared = TFShakeReporter()

    private weak var bridge: TFQaBridge?
    private weak var menu: TFQaMenu?
    private var window: TFQaOverlayWindow?
    private weak var hostKeyWindow: UIWindow?
    private static var swizzled = false

    /// Whether shaking opens anything. On by default; the server still decides whether reports and
    /// QA mode exist at all. Turn it off when the app uses the shake gesture for something else,
    /// and call `show()` from a menu of your own.
    public var isShakeEnabled = true

    private init() {}

    /// Called by `TFCrashBootstrap.start`. Main thread.
    func install(bridge: TFQaBridge, listen: Bool) {
        self.bridge = bridge
        if listen { Self.swizzleOnce() }
    }

    func install(menu: TFQaMenu) {
        self.menu = menu
    }

    /// Does exactly what a shake does — for a host's own menu item. Main thread.
    public func show() {
        guard window == nil else { return }
        let report: (() -> Void)? = bridge?.qaUserReportsEnabled == true
            ? { [weak self] in self?.showReportDialog() } : nil
        if menu?.open(reportProblem: report) == true { return }
        showReportDialog()
    }

    /// Opens the "Report a problem" dialog, skipping the QA menu.
    /// Does nothing while reports are off. Main thread.
    public func showReportDialog() {
        guard window == nil, let bridge, bridge.qaUserReportsEnabled,
              let scene = TFQaMenu.activeScene(),
              let draftId = bridge.qaBeginUserReport()
        else { return }
        present(draftId: draftId, bridge: bridge, scene: scene)
    }

    fileprivate func shakeDetected() {
        guard isShakeEnabled else { return }
        show()
    }

    // MARK: - Dialog

    private func present(draftId: String, bridge: TFQaBridge, scene: UIWindowScene) {
        let overlay = TFQaOverlayWindow(windowScene: scene)
        overlay.backgroundColor = .clear
        overlay.windowLevel = .alert + 2
        overlay.rootViewController = TFQaOverlayViewController()
        overlay.isHidden = false
        window = overlay
        // Before presenting: a text field that takes focus in a window that is not key gets a
        // caret and no keyboard.
        hostKeyWindow = scene.windows.first { $0.isKeyWindow && !($0 is TFQaOverlayWindow) }
            ?? scene.windows.first { !($0 is TFQaOverlayWindow) && !$0.isHidden && $0.windowLevel == .normal }
        overlay.makeKey()

        let disclosure = bridge.qaUserReportDisclosure
        let alert = UIAlertController(
            title: "Report a problem",
            message: disclosure.isEmpty ? nil : disclosure,
            preferredStyle: .alert
        )
        alert.addTextField { field in
            field.placeholder = "What went wrong?"
            field.autocapitalizationType = .sentences
            field.returnKeyType = .send
        }
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel) { [weak self] _ in
            bridge.qaDiscardUserReport(draftId: draftId)
            self?.close()
        })
        alert.addAction(UIAlertAction(title: "Send", style: .default) { [weak self, weak alert] _ in
            let text = alert?.textFields?.first?.text ?? ""
            let result = bridge.qaSubmitUserReport(draftId: draftId, description: text)
            self?.confirm(result)
        })
        overlay.rootViewController?.present(alert, animated: true)
    }

    private func confirm(_ result: TFKitUserReportResult) {
        let message: String
        switch result {
        case .sent: message = "Thanks — your report was sent."
        case .tooSoon: message = "A report was just sent. Try again in a few seconds."
        case .disabled, .notAllowed: message = "Reporting isn't available right now."
        }
        guard let root = window?.rootViewController else { return close() }
        let done = UIAlertController(title: nil, message: message, preferredStyle: .alert)
        done.addAction(UIAlertAction(title: "OK", style: .default) { [weak self] _ in self?.close() })
        root.present(done, animated: true)
    }

    private func close() {
        window?.isHidden = true
        window = nil
        hostKeyWindow?.makeKey()
    }

    // MARK: - Shake gesture

    /// Adds the hook to `UIWindow` itself: if `UIWindow` only inherits `motionEnded`, the method is
    /// added to it rather than replaced on `UIResponder`, so no other responder is touched.
    ///
    /// The original is called with its own selector, not through an exchanged method. UIKit's
    /// `motionEnded` forwards whatever selector it was called with to the next responder, so an
    /// exchanged name reaches the app as an unrecognized selector and crashes it.
    static func swizzleOnce() {
        guard !swizzled else { return }
        swizzled = true
        let selector = #selector(UIResponder.motionEnded(_:with:))
        guard let method = class_getInstanceMethod(UIWindow.self, selector) else { return }
        typealias MotionEnded = @convention(c) (UIWindow, Selector, UIEvent.EventSubtype, UIEvent?) -> Void
        let original = unsafeBitCast(method_getImplementation(method), to: MotionEnded.self)
        let hook: @convention(block) (UIWindow, UIEvent.EventSubtype, UIEvent?) -> Void = { window, motion, event in
            if motion == .motionShake, !(window is TFQaOverlayWindow) {
                MainActor.assumeIsolated { TFShakeReporter.shared.shakeDetected() }
            }
            original(window, selector, motion, event)
        }
        let implementation = imp_implementationWithBlock(hook)
        if !class_addMethod(UIWindow.self, selector, implementation, method_getTypeEncoding(method)) {
            method_setImplementation(method, implementation)
        }
    }
}
