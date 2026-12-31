import QuartzCore
import SwiftUI

public extension View {
    /// Reports `name` as the current screen while this view is on screen.
    ///
    /// Put it on each screen-level SwiftUI view (each navigation destination):
    ///
    /// ```swift
    /// LoadDetailView(load: load)
    ///     .monfloScreen("LoadDetailScreen")
    /// ```
    ///
    /// Without it, SwiftUI screens report nothing useful: a `UIHostingController` is skipped as a
    /// container, so the previous UIKit screen's name stays current, and the redaction screen
    /// denylist, breadcrumbs, performance screen keys and product analytics can't tell SwiftUI
    /// screens apart.
    ///
    /// - The explicit name wins: the hosting controller reappearing doesn't overwrite it.
    /// - Leaving restores: when the view disappears, the name that was current before comes back.
    /// - A UIKit screen pushed on top still reports its own name, as before.
    ///
    /// Names are developer-chosen identifiers, like every Monflo screen name: never put user
    /// content (a load number, a name) in one.
    func monfloScreen(_ name: String) -> some View {
        modifier(TFMonfloScreenModifier(name: name))
    }
}

struct TFMonfloScreenModifier: ViewModifier {
    let name: String
    @State private var token: Int?
    @State private var load = TFSwiftUIScreenLoad()

    func body(content: Content) -> some View {
        load.begin(name)
        return content
            .onAppear {
                load.appeared()
                // SwiftUI can deliver onAppear twice without an onDisappear in between; never
                // leave the first push behind.
                if let token { TFScreenTracker.popExplicit(token) }
                token = TFScreenTracker.pushExplicit(name)
            }
            .onDisappear {
                if let token { TFScreenTracker.popExplicit(token) }
                token = nil
            }
            .onChange(of: name) { newName in
                guard let current = token else { return }
                TFScreenTracker.popExplicit(current)
                token = TFScreenTracker.pushExplicit(newName)
            }
    }
}

/// Times one SwiftUI screen's first load (`screen_ttid`). A reference, so that noting the start
/// from `body` is not a state change and never makes SwiftUI evaluate the view again.
final class TFSwiftUIScreenLoad {
    private var asked = false
    private var pending: (name: String, began: CFTimeInterval)?

    /// First evaluation only: a screen shown again, or redrawn, is not being created.
    func begin(_ name: String) {
        guard !asked else { return }
        asked = true
        let clean = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(200))
        guard !clean.isEmpty, let began = TFPerfMonitor.swiftUIScreenBegan(clean) else { return }
        pending = (clean, began)
    }

    func appeared() {
        guard let load = pending else { return }
        pending = nil
        TFPerfMonitor.swiftUIScreenAppeared(load.name, began: load.began)
    }
}

/// The names `monfloScreen` pushed, layered over the name UIKit last reported.
///
/// The current screen is the top pushed name while SwiftUI is in front (something was pushed,
/// or a hosting controller appeared more recently than any other controller), and otherwise the
/// name of the last UIKit controller that appeared. Pure logic; `TFScreenTracker` locks around it.
struct TFScreenNameStack {
    private(set) var entries: [(token: Int, name: String)] = []
    private(set) var hostName: String?
    private var nextToken = 1
    private var swiftUIInFront = false

    static let maxEntries = 64

    var current: String? {
        swiftUIInFront ? (entries.last?.name ?? hostName) : hostName
    }

    mutating func push(_ name: String) -> Int {
        let token = nextToken
        nextToken += 1
        entries.append((token, name))
        if entries.count > Self.maxEntries { entries.removeFirst() }
        swiftUIInFront = true
        return token
    }

    @discardableResult
    mutating func pop(_ token: Int) -> Bool {
        let before = entries.count
        entries.removeAll { $0.token == token }
        return entries.count != before
    }

    /// A non-SwiftUI controller appeared with this resolved name: it is in front.
    mutating func hostAppeared(_ name: String) -> String? {
        hostName = name
        swiftUIInFront = false
        return current
    }

    /// A SwiftUI hosting controller appeared. With pushed names, the top one is reasserted (a
    /// UIKit screen above it was popped without SwiftUI re-running onAppear). With none, the
    /// pre-existing rule's answer (`fallback`) stands, exactly as before this modifier existed.
    mutating func hostingAppeared(fallback: String?) -> String? {
        swiftUIInFront = true
        if let top = entries.last { return top.name }
        if let fallback { hostName = fallback }
        return fallback
    }
}
