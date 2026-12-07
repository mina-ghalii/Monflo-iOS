import UIKit

/// The window the bubble lives in.
///
/// A separate `UIWindow` rather than a view added to the host's hierarchy, for three reasons
/// that all bite in practice:
///
///  - the host app pushes, presents and replaces its root view controller, and a subview would
///    disappear with it,
///  - a modal presented over full screen would cover an in-hierarchy bubble,
///  - and the wireframe serializer and the screenshot both walk the host's windows, so a bubble
///    inside one would appear in every replay frame and every screenshot.
///
/// `hitTest` returns nil for anything that is not one of our own views, so the window is
/// completely transparent to touches everywhere else. It is never made key: a window that steals
/// key status changes which keyboard the host sees and breaks first-responder chains.
final class TFQaOverlayWindow: UIWindow {
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard let hit = super.hitTest(point, with: event) else { return nil }
        return hit === self || hit === rootViewController?.view ? nil : hit
    }
}

/// Holds the bubble. Deliberately empty of chrome so nothing shifts the host's layout.
final class TFQaOverlayViewController: UIViewController {
    override var prefersStatusBarHidden: Bool { true }
    override var preferredStatusBarUpdateAnimation: UIStatusBarAnimation { .none }
    override func loadView() {
        view = UIView()
        view.backgroundColor = .clear
    }
}

/// The floating QA control: a 56 pt dark pill, docked to an edge, that opens a bottom sheet.
///
/// # Design
///
/// The pill never adopts the host app's style — fixed `#14171C` surface, white glyph, soft
/// shadow, dark sheet and dark alerts — because a QA control that looks like part of the app is
/// one a tester or a screenshot reviewer mistakes for the app. It docks to an edge at ~40 %
/// height, clear of tab bars, FABs and the primary call to action, and springs to the nearer
/// side when dragged; where it was left is remembered per app. Idle shows a neutral record
/// glyph. Recording shows a red ring and a monospaced `mm:ss` timer. Every action lives in a
/// bottom sheet with 48 pt rows; End asks once; success gives the portal link with Copy and
/// Share. Every target is ≥ 44 pt and every control has a VoiceOver label. Geometry and colours:
/// `TFQaBubbleLayout`, which mirrors the shared Kotlin object of the same name.
///
/// # Visibility is not recording
///
/// The pill is shown when `qaIsAvailable` — the server armed QA mode *and* the host unlocked
/// it — never merely because something is recording. An automatic `whole_session` recording on
/// a driver's phone has no bubble at all.
@MainActor
public final class TFQaBubble: NSObject {

    private weak var bridge: TFQaBridge?
    private var window: TFQaOverlayWindow?
    private let pill = TFQaPillView()
    private var sheet: TFQaSheetView?
    private var ticker: Timer?

    private var state: TFKitQaState = .unavailable
    private var portalURL: String?
    private var endRequested = false

    private var onLeft = false
    private var yFraction = TFQaBubbleLayout.defaultYFraction

    private static let sideKey = "io.github.minaghalii.tfcrash.qa.bubbleSide"
    private static let yKey = "io.github.minaghalii.tfcrash.qa.bubbleY"
    private static let reporterKey = "io.github.minaghalii.tfcrash.qa.reporter"

    public init(bridge: TFQaBridge) {
        self.bridge = bridge
        super.init()
        self.state = bridge.qaState
        let defaults = UserDefaults.standard
        onLeft = defaults.bool(forKey: Self.sideKey)
        if defaults.object(forKey: Self.yKey) != nil {
            yFraction = CGFloat(defaults.double(forKey: Self.yKey))
        }
        // Once, here: install() can run again after a teardown and must not stack targets.
        pill.addTarget(self, action: #selector(openActions), for: .touchUpInside)
        pill.addGestureRecognizer(UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:))))
    }

    /// Called by `TFCrashBootstrap`, which owns observation of the bridge.
    ///
    /// The bubble deliberately does not register itself: the bootstrap also has to flip
    /// `TFQaURLProtocol.isRecording` on the same transition, and two observers of one state are
    /// two things that can disagree about it.
    public func update(state: TFKitQaState) {
        let previous = self.state
        self.state = state
        if state == .starting { portalURL = nil }
        refresh()

        // End → idle after the tester asked to end: the moment to hand them the link.
        if endRequested, previous != state, state == .idle || state == .unavailable {
            endRequested = false
            showSuccess()
        }
    }

    public func showPortal(_ url: String) {
        portalURL = url
    }

    public func showNotice(_ message: String) {
        toast(message)
    }

    // ---------------------------------------------------------------- lifecycle

    /// Shows or hides the bubble to match the recorder. Idempotent.
    public func refresh() {
        let available = bridge?.qaIsAvailable ?? false
        if available || sheet != nil || endRequested {
            install()
            render()
        } else {
            teardown()
        }
    }

    public func teardown() {
        ticker?.invalidate()
        ticker = nil
        closeSheet(animated: false)
        pill.removeFromSuperview()
        window?.isHidden = true
        window = nil
    }

    private func install() {
        guard window == nil, let scene = Self.activeScene() else { return }

        let window = TFQaOverlayWindow(windowScene: scene)
        window.backgroundColor = .clear
        // Above alerts (1000) so the bubble is reachable while a modal is up — a tester needs to
        // screenshot the error dialog, which is exactly when it is on screen.
        window.windowLevel = .alert + 1
        window.overrideUserInterfaceStyle = .dark
        window.rootViewController = TFQaOverlayViewController()
        window.isHidden = false
        self.window = window

        window.rootViewController?.view.addSubview(pill)
        layoutPill(animated: false)
    }

    private func render() {
        let recording = state == .recording || state == .starting
        pill.isHidden = !(bridge?.qaIsAvailable ?? false)
        pill.setRecording(recording, elapsedMs: elapsedMs())
        layoutPill(animated: false)

        ticker?.invalidate()
        ticker = nil
        if recording {
            let timer = Timer(
                timeInterval: 1, target: self, selector: #selector(tick), userInfo: nil, repeats: true
            )
            RunLoop.main.add(timer, forMode: .common)
            ticker = timer
        }
    }

    @objc private func tick() {
        pill.setRecording(true, elapsedMs: elapsedMs())
    }

    private func elapsedMs() -> Int64 {
        guard let started = bridge?.qaRecordingStartedAtMs, started > 0 else { return 0 }
        return Int64(Date().timeIntervalSince1970 * 1000) - started
    }

    // ---------------------------------------------------------------- geometry

    private var container: UIView? { window?.rootViewController?.view }

    private func layoutPill(animated: Bool) {
        guard let container else { return }
        let insets = container.safeAreaInsets
        let width = pill.isRecording ? TFQaBubbleLayout.pillRecordingWidth : TFQaBubbleLayout.pillIdleWidth
        let x = TFQaBubbleLayout.dockedLeft(
            onLeft: onLeft, pillWidth: width, containerWidth: container.bounds.width,
            insetLeft: insets.left, insetRight: insets.right
        )
        let y = TFQaBubbleLayout.top(
            forFraction: yFraction, containerHeight: container.bounds.height,
            insetTop: insets.top, insetBottom: insets.bottom
        )
        let frame = CGRect(x: x, y: y, width: width, height: TFQaBubbleLayout.pillHeight)
        guard animated, !UIAccessibility.isReduceMotionEnabled else {
            pill.frame = frame
            return
        }
        UIView.animate(
            withDuration: 0.32, delay: 0, usingSpringWithDamping: 0.8, initialSpringVelocity: 0.4,
            options: [.allowUserInteraction, .beginFromCurrentState],
            animations: { self.pill.frame = frame }
        )
    }

    @objc private func handlePan(_ recognizer: UIPanGestureRecognizer) {
        guard let container else { return }
        let translation = recognizer.translation(in: container)

        switch recognizer.state {
        case .changed:
            pill.center = CGPoint(x: pill.center.x + translation.x, y: pill.center.y + translation.y)
            recognizer.setTranslation(.zero, in: container)
        case .ended, .cancelled, .failed:
            onLeft = TFQaBubbleLayout.snapsLeft(centerX: pill.center.x, containerWidth: container.bounds.width)
            let insets = container.safeAreaInsets
            let top = TFQaBubbleLayout.clampTop(
                pill.frame.minY, containerHeight: container.bounds.height,
                insetTop: insets.top, insetBottom: insets.bottom
            )
            yFraction = TFQaBubbleLayout.fraction(forTop: top, containerHeight: container.bounds.height)
            UserDefaults.standard.set(onLeft, forKey: Self.sideKey)
            UserDefaults.standard.set(Double(yFraction), forKey: Self.yKey)
            layoutPill(animated: true)
        default:
            break
        }
    }

    // ---------------------------------------------------------------- sheets

    @objc private func openActions() {
        guard let bridge else { return }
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
        rows.append(.init(title: "Cancel", hint: "Closes this menu") {})

        openSheet(
            title: recording ? "QA session" : "QA recorder",
            subtitle: recording
                ? "Recording · " + TFQaBubbleLayout.formatElapsed(ms: elapsedMs())
                : "Records taps, screens, logs and network — including request and response bodies.",
            link: nil,
            rows: rows
        )
    }

    private func showSuccess() {
        install()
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
        guard let container else { return }
        closeSheet(animated: false)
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
            // A success sheet shown after the bubble lost availability leaves nothing behind.
            self?.refresh()
        }
    }

    // ---------------------------------------------------------------- actions

    private func alert(_ title: String, _ message: String?) -> UIAlertController {
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.overrideUserInterfaceStyle = .dark
        return alert
    }

    private func present(_ controller: UIViewController) {
        window?.rootViewController?.present(controller, animated: true)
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
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        alert.addAction(UIAlertAction(title: "Start", style: .default) { [weak self, weak alert] _ in
            let title = alert?.textFields?.first?.text ?? ""
            let reporter = alert?.textFields?.last?.text ?? ""
            UserDefaults.standard.set(reporter, forKey: Self.reporterKey)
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
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        alert.addAction(UIAlertAction(title: "Add", style: .default) { [weak self, weak alert] _ in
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
        alert.addAction(UIAlertAction(title: "Keep recording", style: .cancel))
        alert.addAction(UIAlertAction(title: "End session", style: .destructive) { [weak self, weak alert] _ in
            self?.endRequested = true
            self?.bridge?.qaEndSession(notes: alert?.textFields?.first?.text ?? "")
        })
        present(alert)
    }

    private func share(_ url: String) {
        guard let presenter = window?.rootViewController else { return }
        let controller = UIActivityViewController(activityItems: [URL(string: url) ?? url], applicationActivities: nil)
        controller.overrideUserInterfaceStyle = .dark
        // iPad requires an anchor; the pill is where the tester's attention already is.
        controller.popoverPresentationController?.sourceView = pill
        controller.popoverPresentationController?.sourceRect = pill.bounds
        presenter.present(controller, animated: true)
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
        guard let container, !UIAccessibility.isReduceMotionEnabled else { return }
        let flash = UIView(frame: container.bounds)
        flash.backgroundColor = .white
        flash.isUserInteractionEnabled = false
        container.insertSubview(flash, belowSubview: pill)
        UIView.animate(withDuration: 0.25, animations: { flash.alpha = 0 }) { _ in
            flash.removeFromSuperview()
        }
    }

    private func toast(_ message: String) {
        UIAccessibility.post(notification: .announcement, argument: message)
        guard let container else { return }

        let label = TFQaPaddedLabel()
        label.text = message
        label.numberOfLines = 0
        label.font = .systemFont(ofSize: 14, weight: .medium)
        label.textColor = TFQaBubbleLayout.onSurface
        label.backgroundColor = TFQaBubbleLayout.surface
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
            UIView.animate(withDuration: 0.3, delay: 2.4, animations: { label.alpha = 0 }) { _ in
                label.removeFromSuperview()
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
    /// no bubble at all — a driver on a production build never has one). Only an explicit OK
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

// MARK: - The pill

/// One control, so VoiceOver sees one button with one label and a live value.
final class TFQaPillView: UIControl {

    private(set) var isRecording = false
    private let ring = CAShapeLayer()
    private let idleRing = CAShapeLayer()
    private let idleDot = CAShapeLayer()
    private let recordDot = CAShapeLayer()
    private let timer = UILabel()

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = TFQaBubbleLayout.surface
        layer.cornerRadius = TFQaBubbleLayout.pillHeight / 2
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOpacity = 0.3
        layer.shadowRadius = 8
        layer.shadowOffset = CGSize(width: 0, height: 3)

        idleRing.fillColor = UIColor.clear.cgColor
        idleRing.strokeColor = TFQaBubbleLayout.onSurface.cgColor
        idleRing.lineWidth = 2
        idleDot.fillColor = TFQaBubbleLayout.onSurface.cgColor
        ring.fillColor = UIColor.clear.cgColor
        ring.strokeColor = TFQaBubbleLayout.recordRing.cgColor
        ring.lineWidth = 3
        recordDot.fillColor = TFQaBubbleLayout.recordAccent.cgColor
        [idleRing, idleDot, ring, recordDot].forEach(layer.addSublayer)

        timer.font = .monospacedSystemFont(ofSize: 15, weight: .semibold)
        timer.textColor = TFQaBubbleLayout.onSurface
        timer.isAccessibilityElement = false
        addSubview(timer)

        isAccessibilityElement = true
        accessibilityTraits = .button
        accessibilityLabel = "QA recorder"
        accessibilityHint = "Opens the QA menu. Drag to move."
        setRecording(false, elapsedMs: 0)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func setRecording(_ recording: Bool, elapsedMs: Int64) {
        isRecording = recording
        timer.text = TFQaBubbleLayout.formatElapsed(ms: elapsedMs)
        accessibilityValue = TFQaBubbleLayout.accessibilityValue(recording: recording, elapsedMs: elapsedMs)
        idleRing.isHidden = recording
        idleDot.isHidden = recording
        ring.isHidden = !recording
        recordDot.isHidden = !recording
        timer.isHidden = !recording
        setNeedsLayout()
    }

    override var isHighlighted: Bool {
        didSet { alpha = isHighlighted ? 0.8 : 1 }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let h = bounds.height
        layer.shadowPath = UIBezierPath(roundedRect: bounds, cornerRadius: h / 2).cgPath
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        idleRing.path = UIBezierPath(arcCenter: center, radius: 10, startAngle: 0, endAngle: .pi * 2, clockwise: true).cgPath
        idleDot.path = UIBezierPath(arcCenter: center, radius: 5.5, startAngle: 0, endAngle: .pi * 2, clockwise: true).cgPath
        ring.path = UIBezierPath(roundedRect: bounds.insetBy(dx: 1.5, dy: 1.5), cornerRadius: h / 2 - 1.5).cgPath
        let dotCenter = CGPoint(x: 22, y: bounds.midY)
        recordDot.path = UIBezierPath(arcCenter: dotCenter, radius: 6, startAngle: 0, endAngle: .pi * 2, clockwise: true).cgPath
        timer.frame = CGRect(x: 34, y: 0, width: bounds.width - 40, height: h)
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
    private let onClose: () -> Void

    init(title: String, subtitle: String, link: String?, rows: [Row], onClose: @escaping () -> Void) {
        self.onClose = onClose
        super.init(frame: .zero)

        scrim.backgroundColor = UIColor.black.withAlphaComponent(0.45)
        scrim.accessibilityLabel = "Close menu"
        scrim.addTarget(self, action: #selector(close), for: .touchUpInside)
        scrim.frame = bounds
        scrim.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        addSubview(scrim)

        panel.backgroundColor = TFQaBubbleLayout.sheetSurface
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

        let heading = Self.label(title, size: 17, weight: .semibold, color: TFQaBubbleLayout.onSurface)
        heading.accessibilityTraits = .header
        stack.addArrangedSubview(heading)
        stack.addArrangedSubview(Self.label(subtitle, size: 13, weight: .regular, color: TFQaBubbleLayout.onSurfaceMuted))
        if let link {
            let linkLabel = Self.label(link, size: 14, weight: .regular, color: TFQaBubbleLayout.recordAccent)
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
        button.setTitleColor(row.destructive ? TFQaBubbleLayout.recordAccent : TFQaBubbleLayout.onSurface, for: .normal)
        button.titleLabel?.font = .systemFont(ofSize: 17, weight: .regular)
        button.titleLabel?.adjustsFontForContentSizeCategory = true
        button.contentHorizontalAlignment = .leading
        button.contentEdgeInsets = UIEdgeInsets(top: 0, left: 12, bottom: 0, right: 12)
        button.accessibilityHint = row.hint
        button.heightAnchor.constraint(greaterThanOrEqualToConstant: TFQaBubbleLayout.sheetRowHeight).isActive = true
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
