import UIKit

/// The window the QA menu and its dialogs live in, only while one of them is on screen.
///
/// A separate `UIWindow` rather than a view added to the host's hierarchy, for three reasons
/// that all bite in practice:
///
///  - the host app pushes, presents and replaces its root view controller, and a subview would
///    disappear with it,
///  - a modal presented over full screen would cover an in-hierarchy menu,
///  - and the wireframe serializer and the screenshot both walk the host's windows, so a menu
///    inside one would appear in every replay frame and every screenshot.
///
/// `hitTest` returns nil for anything that is not one of our own views, so the window is
/// completely transparent to touches everywhere else. It is key only while one of our dialogs is
/// up, whose text fields need it: a window that steals key status changes which keyboard the host
/// sees, breaks first-responder chains, and hides the host from VoiceOver and UI tests. A tap on
/// the menu would otherwise be enough to take it; `TFQaMenu` hands it back after a dialog.
final class TFQaOverlayWindow: UIWindow {
    var acceptsKey = true

    @available(iOS 15.0, *)
    override var canBecomeKey: Bool { acceptsKey }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard let hit = super.hitTest(point, with: event) else { return nil }
        // Modal: a tap outside the share sheet has to reach UIKit, which closes it, not the host.
        if rootViewController?.presentedViewController != nil { return hit }
        return hit === self || hit === rootViewController?.view ? nil : hit
    }
}

/// Holds the menu. Deliberately empty of chrome so nothing shifts the host's layout.
final class TFQaOverlayViewController: UIViewController {
    override func loadView() {
        view = UIView()
        view.backgroundColor = .clear
    }
}

/// The QA menu: a dark bottom sheet, opened by shaking the phone.
///
/// Nothing is on screen until the shake: no button floats over the host's UI. `TFShakeReporter`
/// owns the gesture and asks this for the menu first.
///
/// # Design
///
/// The menu never adopts the host app's style — fixed dark surfaces and dark alerts — because a QA
/// control that looks like part of the app is one a tester or a screenshot reviewer mistakes for
/// the app. 48 pt rows; End asks once; success gives the portal link with Copy and Share.
/// Colours: `TFQaMenuStyle`, which mirrors the shared Kotlin object of the same name.
///
/// # Who gets it
///
/// Only when `qaIsAvailable` — the server armed QA mode *and* the host unlocked it — never merely
/// because something is recording. A driver whose phone records automatically gets no menu.
@MainActor
public final class TFQaMenu: NSObject {

    private weak var bridge: TFQaBridge?
    private var window: TFQaOverlayWindow?
    private weak var hostKeyWindow: UIWindow?
    private var sheet: TFQaSheetView?
    private var dialogUp = false
    /// Toasts and flashes on screen. The window goes when the last of them does.
    private var transients = 0

    private var portalURL: String?
    private var startRequested = false
    private var endRequested = false

    private static let reporterKey = "io.github.minaghalii.tfcrash.qa.reporter"

    public init(bridge: TFQaBridge) {
        self.bridge = bridge
        super.init()
    }

    /// Called by `TFCrashBootstrap`, which owns observation of the bridge.
    ///
    /// The menu deliberately does not register itself: the bootstrap also has to flip
    /// `TFQaURLProtocol.isRecording` on the same transition, and two observers of one state are
    /// two things that can disagree about it.
    public func update(state: TFKitQaState) {
        switch state {
        case .starting:
            portalURL = nil
        case .recording:
            guard startRequested else { return }
            startRequested = false
            // Nothing on screen says so otherwise, and nothing else says how to stop.
            toast("Recording. Shake the phone to add a note or stop.")
        case .idle, .unavailable:
            startRequested = false
            // The tester asked to end: the moment to hand them the link.
            guard endRequested else { return }
            endRequested = false
            showSuccess()
        case .ending:
            break
        }
    }

    public func showPortal(_ url: String) {
        portalURL = url
    }

    public func showNotice(_ message: String) {
        toast(message)
    }

    // ---------------------------------------------------------------- lifecycle

    /// Opens the menu. False when this person may not record, so the caller can offer the report
    /// dialog instead. `reportProblem` adds a "Report a problem" row.
    func open(reportProblem: (() -> Void)?) -> Bool {
        guard let bridge, bridge.qaIsAvailable else { return false }
        // A second shake while the menu or one of its dialogs is up changes nothing.
        guard sheet == nil, !dialogUp else { return true }
        openActions(bridge: bridge, reportProblem: reportProblem)
        return true
    }

    public func teardown() {
        sheet?.removeFromSuperview()
        sheet = nil
        dialogUp = false
        window?.isHidden = true
        window = nil
    }

    private func install() {
        guard window == nil, let scene = Self.activeScene() else { return }

        let window = TFQaOverlayWindow(windowScene: scene)
        window.backgroundColor = .clear
        // Above alerts (1000) so the menu is usable while a modal is up — a tester needs to
        // screenshot the error dialog, which is exactly when it is on screen.
        window.windowLevel = .alert + 1
        window.overrideUserInterfaceStyle = .dark
        window.rootViewController = TFQaOverlayViewController()
        window.acceptsKey = false
        window.isHidden = false
        self.window = window
    }

    /// Takes the window away once nothing of ours is showing.
    private func releaseWindow() {
        guard sheet == nil, !dialogUp, transients == 0 else { return }
        window?.isHidden = true
        window = nil
    }

    private func elapsedMs() -> Int64 {
        guard let started = bridge?.qaRecordingStartedAtMs, started > 0 else { return 0 }
        return Int64(Date().timeIntervalSince1970 * 1000) - started
    }

    private func elapsedLine() -> String { "Recording · " + TFQaMenuStyle.formatElapsed(ms: elapsedMs()) }

    private var container: UIView? { window?.rootViewController?.view }

    // ---------------------------------------------------------------- sheets

    private func openActions(bridge: TFQaBridge, reportProblem: (() -> Void)?) {
        let recording = bridge.qaIsRecording
        var rows: [TFQaSheetView.Row] = []
        if recording {
            rows.append(.init(title: "Take screenshot", hint: "Captures this screen, with inputs masked") { [weak self] in
                self?.takeScreenshot()
            })
            rows.append(.init(title: "Add note", hint: "Adds a note to the repro steps") { [weak self] in
                self?.promptNote()
            })
            rows.append(.init(title: "End session", hint: "Stops and uploads the recording", destructive: true) { [weak self] in
                self?.confirmEnd()
            })
        } else {
            rows.append(.init(title: "Start session", hint: "Starts recording a QA session") { [weak self] in
                self?.promptStart()
            })
        }
        if let reportProblem {
            rows.append(.init(title: "Report a problem", hint: "Sends a report without recording", action: reportProblem))
        }
        rows.append(.init(title: "Cancel", hint: "Closes this menu") {})

        openSheet(
            title: recording ? "QA session" : "QA recorder",
            subtitle: recording
                ? elapsedLine()
                : bridge.qaRecordingSummary,
            link: nil,
            rows: rows
        )
        if recording { sheet?.updateSubtitle(everySecond: { [weak self] in self?.elapsedLine() }) }
    }

    private func showSuccess() {
        guard let url = portalURL else {
            openSheet(
                title: "Session ended",
                subtitle: "The recording has been uploaded. Find it in the QA portal.",
                link: nil,
                rows: [.init(title: "Done", hint: "Closes this panel") {}]
            )
            return
        }
        openSheet(
            title: "Session saved",
            subtitle: "Share this link in the bug report.",
            link: url,
            rows: [
                .init(title: "Copy link", hint: "Copies the session link") { [weak self] in
                    UIPasteboard.general.string = url
                    self?.toast("Link copied")
                },
                .init(title: "Share link", hint: "Shares the session link") { [weak self] in
                    self?.share(url)
                },
                .init(title: "Done", hint: "Closes this panel") {},
            ]
        )
    }

    private func openSheet(title: String, subtitle: String, link: String?, rows: [TFQaSheetView.Row]) {
        closeSheet(animated: false)
        install()
        guard let container else { return }
        // The keyboard is drawn above every window, so an open one hides the whole sheet.
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        let sheet = TFQaSheetView(title: title, subtitle: subtitle, link: link, rows: rows) { [weak self] in
            self?.closeSheet(animated: true)
        }
        sheet.frame = container.bounds
        sheet.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        container.addSubview(sheet)
        self.sheet = sheet
        sheet.present()
    }

    private func closeSheet(animated: Bool) {
        guard let sheet else { return }
        self.sheet = nil
        sheet.dismiss(animated: animated) { [weak self] in
            self?.releaseWindow()
        }
    }

    // ---------------------------------------------------------------- actions

    private func alert(_ title: String, _ message: String?) -> UIAlertController {
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.overrideUserInterfaceStyle = .dark
        return alert
    }

    private func present(_ controller: UIViewController) {
        install()
        if let key = window?.windowScene?.windows.first(where: \.isKeyWindow), key !== window {
            hostKeyWindow = key
        }
        dialogUp = true
        // Before presenting: a text field that takes focus in a window that is not key gets a
        // caret and no keyboard.
        window?.acceptsKey = true
        window?.makeKey()
        window?.rootViewController?.present(controller, animated: true)
    }

    /// UIKit leaves the overlay key once a dialog closes, and until the next tap the host is then
    /// missing from the accessibility tree. Every way out of a dialog calls this.
    private func returnKeyToHost() {
        window?.acceptsKey = false
        let host = hostKeyWindow ?? window?.windowScene?.windows.first {
            !($0 is TFQaOverlayWindow) && !$0.isHidden && $0.windowLevel == .normal
        }
        host?.makeKey()
        dialogUp = false
        releaseWindow()
    }

    private func promptStart() {
        let alert = alert("Start QA session", "What is the bug? This title is what a developer sees first.")
        alert.addTextField { field in
            field.placeholder = "e.g. Pull to refresh does not update the ETA"
            field.autocapitalizationType = .sentences
            field.accessibilityLabel = "Bug title"
        }
        alert.addTextField { field in
            field.placeholder = "Your name (optional)"
            field.text = UserDefaults.standard.string(forKey: Self.reporterKey)
            field.textContentType = .name
            field.accessibilityLabel = "Your name"
        }
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel) { [weak self] _ in self?.returnKeyToHost() })
        alert.addAction(UIAlertAction(title: "Start", style: .default) { [weak self, weak alert] _ in
            self?.returnKeyToHost()
            let title = alert?.textFields?.first?.text ?? ""
            let reporter = alert?.textFields?.last?.text ?? ""
            UserDefaults.standard.set(reporter, forKey: Self.reporterKey)
            self?.startRequested = true
            self?.bridge?.qaStartSession(title: title, reporter: reporter)
        })
        present(alert)
    }

    private func promptNote() {
        let alert = alert("Add note", nil)
        alert.addTextField { field in
            field.placeholder = "What just happened?"
            field.autocapitalizationType = .sentences
            field.accessibilityLabel = "Note"
        }
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel) { [weak self] _ in self?.returnKeyToHost() })
        alert.addAction(UIAlertAction(title: "Add", style: .default) { [weak self, weak alert] _ in
            self?.returnKeyToHost()
            let text = (alert?.textFields?.first?.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return }
            self?.bridge?.qaAddNote(text)
            self?.toast("Note added")
        })
        present(alert)
    }

    /// The one confirmation End asks for. Notes are optional and live in the same alert.
    private func confirmEnd() {
        let alert = alert("End session?", "The recording stops and uploads. Notes appear at the top of it.")
        alert.addTextField { field in
            field.placeholder = "Expected vs actual (optional)"
            field.autocapitalizationType = .sentences
            field.accessibilityLabel = "Notes"
        }
        alert.addAction(UIAlertAction(title: "Keep recording", style: .cancel) { [weak self] _ in self?.returnKeyToHost() })
        alert.addAction(UIAlertAction(title: "End session", style: .destructive) { [weak self, weak alert] _ in
            self?.returnKeyToHost()
            self?.endRequested = true
            self?.bridge?.qaEndSession(notes: alert?.textFields?.first?.text ?? "")
        })
        present(alert)
    }

    private func share(_ url: String) {
        let controller = UIActivityViewController(activityItems: [URL(string: url) ?? url], applicationActivities: nil)
        controller.overrideUserInterfaceStyle = .dark
        // iPad requires an anchor; the menu it came from was at the bottom of the screen.
        install()
        if let container {
            controller.popoverPresentationController?.sourceView = container
            controller.popoverPresentationController?.sourceRect =
                CGRect(x: container.bounds.midX, y: container.bounds.maxY - 1, width: 1, height: 1)
        }
        controller.completionWithItemsHandler = { [weak self] _, _, _, _ in self?.returnKeyToHost() }
        present(controller)
    }

    private func takeScreenshot() {
        guard let bridge, bridge.qaCapturesScreenshots else {
            toast("Screenshots are disabled for this app")
            return
        }
        // One runloop turn so the sheet is gone before the capture. (The overlay window is
        // excluded from the image anyway; this is belt and braces.)
        DispatchQueue.main.async { [weak self] in
            TFQaScreenshot.capture(maskedViews: bridge.qaMaskedViews) { result in
                DispatchQueue.main.async {
                    guard let self else { return }
                    guard let result else {
                        self.toast("Could not capture the screen")
                        return
                    }
                    bridge.qaRecordScreenshot(
                        image: result.jpeg,
                        contentType: "image/jpeg",
                        width: result.width,
                        height: result.height,
                        scale: Float(result.scale),
                        screen: nil,
                        note: nil,
                        kind: "manual"
                    )
                    self.flashCaptureFeedback()
                }
            }
        }
    }

    /// A brief white flash, the same feedback the system screenshot gives.
    private func flashCaptureFeedback() {
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        UIAccessibility.post(notification: .announcement, argument: "Screenshot added")
        guard !UIAccessibility.isReduceMotionEnabled else { return }
        install()
        guard let container else { return }
        transients += 1
        let flash = UIView(frame: container.bounds)
        flash.backgroundColor = .white
        flash.isUserInteractionEnabled = false
        container.addSubview(flash)
        UIView.animate(withDuration: 0.25, animations: { flash.alpha = 0 }) { [weak self] _ in
            flash.removeFromSuperview()
            self?.transients -= 1
            self?.releaseWindow()
        }
    }

    private func toast(_ message: String) {
        UIAccessibility.post(notification: .announcement, argument: message)
        install()
        guard let container else { return }
        transients += 1

        let label = TFQaPaddedLabel()
        label.text = message
        label.numberOfLines = 0
        label.font = .systemFont(ofSize: 14, weight: .medium)
        label.textColor = TFQaMenuStyle.onSurface
        label.backgroundColor = TFQaMenuStyle.surface
        label.layer.cornerRadius = 12
        label.layer.masksToBounds = true
        label.textAlignment = .center
        label.isUserInteractionEnabled = false
        label.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(label)

        NSLayoutConstraint.activate([
            label.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            label.bottomAnchor.constraint(equalTo: container.safeAreaLayoutGuide.bottomAnchor, constant: -40),
            label.widthAnchor.constraint(lessThanOrEqualTo: container.widthAnchor, multiplier: 0.8),
        ])

        label.alpha = 0
        UIView.animate(withDuration: 0.2, animations: { label.alpha = 1 }) { _ in
            UIView.animate(withDuration: 0.3, delay: 2.4, animations: { label.alpha = 0 }) { [weak self] _ in
                label.removeFromSuperview()
                self?.transients -= 1
                self?.releaseWindow()
            }
        }
    }

    static func activeScene() -> UIWindowScene? {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive }
            ?? UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
    }

    // ---------------------------------------------------------------- recording notice

    private static var noticeWindow: TFQaOverlayWindow?

    /// Shows the notice before an automatic recording, in its own overlay window (there may be
    /// no QA menu at all — a driver on a production build never has one). Only an explicit OK
    /// answers yes.
    static func presentRecordingNotice(_ message: String, answer: @escaping (Bool) -> Void) {
        guard noticeWindow == nil, let scene = activeScene() else {
            if noticeWindow == nil { answer(false) }
            return
        }
        let window = TFQaOverlayWindow(windowScene: scene)
        window.backgroundColor = .clear
        window.windowLevel = .alert + 2
        window.rootViewController = TFQaOverlayViewController()
        window.isHidden = false
        noticeWindow = window

        let finish: (Bool) -> Void = { accepted in
            answer(accepted)
            noticeWindow?.isHidden = true
            noticeWindow = nil
        }
        let alert = UIAlertController(title: "Session recording", message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Don't record", style: .cancel) { _ in finish(false) })
        alert.addAction(UIAlertAction(title: "OK", style: .default) { _ in finish(true) })
        window.rootViewController?.present(alert, animated: true)
    }
}

// MARK: - The sheet

/// A dark bottom sheet with 48 pt rows over a scrim that dismisses it.
final class TFQaSheetView: UIView {

    struct Row {
        let title: String
        let hint: String
        var destructive = false
        let action: () -> Void
    }

    private let scrim = UIButton(type: .custom)
    private let panel = UIView()
    private let subtitleLabel: UILabel
    private var ticker: Timer?
    private let onClose: () -> Void

    init(title: String, subtitle: String, link: String?, rows: [Row], onClose: @escaping () -> Void) {
        self.onClose = onClose
        subtitleLabel = Self.label(subtitle, size: 13, weight: .regular, color: TFQaMenuStyle.onSurfaceMuted)
        super.init(frame: .zero)

        scrim.backgroundColor = UIColor.black.withAlphaComponent(0.45)
        scrim.accessibilityLabel = "Close menu"
        scrim.addTarget(self, action: #selector(close), for: .touchUpInside)
        scrim.frame = bounds
        scrim.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        addSubview(scrim)

        panel.backgroundColor = TFQaMenuStyle.sheetSurface
        panel.layer.cornerRadius = 16
        panel.layer.maskedCorners = [.layerMinXMinYCorner, .layerMaxXMinYCorner]
        panel.accessibilityViewIsModal = true
        panel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(panel)

        let stack = UIStackView()
        stack.axis = .vertical
        stack.spacing = 0
        stack.translatesAutoresizingMaskIntoConstraints = false
        panel.addSubview(stack)

        let heading = Self.label(title, size: 17, weight: .semibold, color: TFQaMenuStyle.onSurface)
        heading.accessibilityTraits = .header
        stack.addArrangedSubview(heading)
        stack.addArrangedSubview(subtitleLabel)
        if let link {
            let linkLabel = Self.label(link, size: 14, weight: .regular, color: TFQaMenuStyle.recordAccent)
            linkLabel.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
            linkLabel.accessibilityLabel = "Session link, \(link)"
            stack.addArrangedSubview(linkLabel)
        }
        stack.setCustomSpacing(8, after: stack.arrangedSubviews.last!)
        for row in rows {
            stack.addArrangedSubview(button(for: row))
        }

        NSLayoutConstraint.activate([
            panel.leadingAnchor.constraint(equalTo: leadingAnchor),
            panel.trailingAnchor.constraint(equalTo: trailingAnchor),
            panel.bottomAnchor.constraint(equalTo: bottomAnchor),
            stack.topAnchor.constraint(equalTo: panel.topAnchor, constant: 14),
            stack.leadingAnchor.constraint(equalTo: panel.safeAreaLayoutGuide.leadingAnchor, constant: 8),
            stack.trailingAnchor.constraint(equalTo: panel.safeAreaLayoutGuide.trailingAnchor, constant: -8),
            stack.bottomAnchor.constraint(equalTo: panel.safeAreaLayoutGuide.bottomAnchor, constant: -8),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// Rewrites the subtitle once a second for as long as the sheet is on screen.
    func updateSubtitle(everySecond text: @escaping () -> String?) {
        ticker?.invalidate()
        ticker = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] timer in
            guard let self, let line = text() else { return timer.invalidate() }
            self.subtitleLabel.text = line
        }
    }

    override func willMove(toSuperview newSuperview: UIView?) {
        super.willMove(toSuperview: newSuperview)
        if newSuperview == nil { ticker?.invalidate() }
    }

    func present() {
        layoutIfNeeded()
        UIAccessibility.post(notification: .screenChanged, argument: panel)
        guard !UIAccessibility.isReduceMotionEnabled else { return }
        scrim.alpha = 0
        panel.transform = CGAffineTransform(translationX: 0, y: panel.bounds.height + 40)
        UIView.animate(withDuration: 0.25, delay: 0, options: .curveEaseOut) {
            self.scrim.alpha = 1
            self.panel.transform = .identity
        }
    }

    func dismiss(animated: Bool, completion: @escaping () -> Void) {
        guard animated, !UIAccessibility.isReduceMotionEnabled else {
            removeFromSuperview()
            completion()
            return
        }
        UIView.animate(withDuration: 0.18, animations: {
            self.scrim.alpha = 0
            self.panel.transform = CGAffineTransform(translationX: 0, y: self.panel.bounds.height + 40)
        }, completion: { _ in
            self.removeFromSuperview()
            completion()
        })
    }

    @objc private func close() { onClose() }

    private func button(for row: Row) -> UIButton {
        let button = UIButton(type: .system)
        button.setTitle(row.title, for: .normal)
        button.setTitleColor(row.destructive ? TFQaMenuStyle.recordAccent : TFQaMenuStyle.onSurface, for: .normal)
        button.titleLabel?.font = .systemFont(ofSize: 17, weight: .regular)
        button.titleLabel?.adjustsFontForContentSizeCategory = true
        button.contentHorizontalAlignment = .leading
        button.contentEdgeInsets = UIEdgeInsets(top: 0, left: 12, bottom: 0, right: 12)
        button.accessibilityHint = row.hint
        button.heightAnchor.constraint(greaterThanOrEqualToConstant: TFQaMenuStyle.sheetRowHeight).isActive = true
        button.addAction(UIAction { [weak self] _ in
            self?.onClose()
            row.action()
        }, for: .touchUpInside)
        return button
    }

    private static func label(_ text: String, size: CGFloat, weight: UIFont.Weight, color: UIColor) -> UILabel {
        let label = TFQaPaddedLabel()
        label.text = text
        label.numberOfLines = 0
        label.font = .systemFont(ofSize: size, weight: weight)
        label.textColor = color
        return label
    }
}

/// A label with insets, so text does not sit jammed against its container.
final class TFQaPaddedLabel: UILabel {
    private let insets = UIEdgeInsets(top: 6, left: 14, bottom: 6, right: 14)

    override func drawText(in rect: CGRect) {
        super.drawText(in: rect.inset(by: insets))
    }

    override var intrinsicContentSize: CGSize {
        let size = super.intrinsicContentSize
        return CGSize(
            width: size.width + insets.left + insets.right,
            height: size.height + insets.top + insets.bottom
        )
    }

    override func textRect(forBounds bounds: CGRect, limitedToNumberOfLines numberOfLines: Int) -> CGRect {
        let rect = super.textRect(forBounds: bounds.inset(by: insets), limitedToNumberOfLines: numberOfLines)
        return rect.inset(by: UIEdgeInsets(
            top: -insets.top, left: -insets.left, bottom: -insets.bottom, right: -insets.right
        ))
    }
}
