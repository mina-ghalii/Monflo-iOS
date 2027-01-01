import Foundation
import ObjectiveC

/// Times `URLSession` requests for performance monitoring. Metadata only.
///
/// # How, and why not the QA `URLProtocol`
///
/// The QA interceptor proxies a request through its own session. That is acceptable for a
/// tester's recording; it is not for production traffic in 10% of drivers' sessions, because a
/// proxied request no longer reaches the host's own `URLSessionDelegate` — certificate pinning
/// and custom auth challenges would silently stop applying. So this never touches the request.
///
/// Instead it hooks `resume` (the one entry point every task, from every session, passes
/// through — the technique AFNetworking used for years) and, for a sampled request, observes the
/// task's `state` with KVO until it is `.completed`. It does not set a delegate, does not touch a
/// body, a header or the response data, and does not change the task in any way. (`TraceTracker`
/// shares the hook and does add two headers, for hosts the environment lists.) A class layout
/// it does not recognise just means no hook: the failure mode is "no network metrics", never a
/// broken request.
///
/// What is recorded: the method, the URL without query, fragment or credentials (the shared core
/// templates the path), the status code, and resume → completion. Cancelled tasks are not
/// timed — a cancellation is the app's decision, not a network outcome. An untimed or cancelled
/// request in a collecting session is still noted (`perfNoteRequest`), so the session's use of
/// the endpoint is counted once. Requests the QA interceptor re-issues internally are skipped so
/// a recorded request is not counted twice.
enum PerfNetworkTracker {

    private nonisolated(unsafe) static var installed = false
    private nonisolated(unsafe) static var observationKey: UInt8 = 0

    /// Installs the `resume` hook. Idempotent. Cheap enough for the main thread at launch.
    static func install() {
        guard !installed else { return }
        installed = true

        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        guard let url = URL(string: "https://127.0.0.1/") else { return }
        let probe = session.dataTask(with: url)
        defer { probe.cancel() }

        let selector = NSSelectorFromString("resume")
        var current: AnyClass? = type(of: probe)
        // Hook every class in the chain that has its own `resume`; a subclass's implementation may
        // call super, which `willResume` tolerates (it is idempotent per task).
        while let cls = current, let method = class_getInstanceMethod(cls, selector) {
            let superclass: AnyClass? = class_getSuperclass(cls)
            let inherited = superclass.flatMap { class_getInstanceMethod($0, selector) }
            if inherited == nil || method_getImplementation(inherited!) != method_getImplementation(method) {
                hook(method, selector)
            }
            current = superclass
        }
    }

    private typealias ResumeIMP = @convention(c) (AnyObject, Selector) -> Void

    private static func hook(_ method: Method, _ selector: Selector) {
        let original = unsafeBitCast(method_getImplementation(method), to: ResumeIMP.self)
        let replacement: @convention(block) (AnyObject) -> Void = { object in
            if let task = object as? URLSessionTask {
                TraceTracker.willResume(task)
                PerfNetworkTracker.willResume(task)
            }
            original(object, selector)
        }
        method_setImplementation(method, imp_implementationWithBlock(replacement))
    }

    /// Called on every `resume`, on the caller's thread. Must stay cheap for an unsampled request.
    static func willResume(_ task: URLSessionTask) {
        guard objc_getAssociatedObject(task, &observationKey) == nil,
              let request = task.originalRequest,
              let url = request.url,
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              !QaURLProtocol.isInternalRequest(request),
              let bridge = PerfMonitor.bridge
        else { return }

        let method = request.httpMethod ?? "GET"
        guard bridge.perfShouldMeasureRequest() else {
            // Not timed, but this session still called the endpoint (API sunset). Skipped in
            // sessions that don't collect, which is most of them.
            if bridge.perfIsCollecting, let metadataURL = metadataURL(url) {
                bridge.perfNoteRequest(method: method, url: metadataURL)
            }
            return
        }
        guard let metadataURL = metadataURL(url) else { return }
        let started = CFAbsoluteTimeGetCurrent()
        let observation = task.observe(\.state, options: [.new]) { task, _ in
            guard task.state == .completed else { return }
            finish(task, method: method, url: metadataURL, started: started)
        }
        objc_setAssociatedObject(task, &observationKey, observation, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    }

    private static func finish(_ task: URLSessionTask, method: String, url: String, started: CFAbsoluteTime) {
        // Once per task: drop the observation (KVO can re-announce `.completed`) and leave a marker
        // so a later `resume` of the same task is not observed again.
        guard let observation = objc_getAssociatedObject(task, &observationKey) as? NSKeyValueObservation else {
            return
        }
        observation.invalidate()
        objc_setAssociatedObject(task, &observationKey, NSNull(), .OBJC_ASSOCIATION_RETAIN_NONATOMIC)

        if let error = task.error as? URLError, error.code == .cancelled {
            // A cancellation is the app's decision, so no timing; the endpoint was still called.
            PerfMonitor.bridge?.perfNoteRequest(method: method, url: url)
            return
        }
        let status = task.error == nil ? ((task.response as? HTTPURLResponse)?.statusCode ?? 0) : 0
        let durationMs = Int64(max(0, CFAbsoluteTimeGetCurrent() - started) * 1000)
        PerfMonitor.bridge?.perfRecordNetwork(method: method, url: url, statusCode: status, durationMs: durationMs)
    }

    /// `scheme://host[:port]/path` — no query, fragment or credentials leave this function. The
    /// port only lets the shared core recognise its own server; it is never part of a metric key.
    static func metadataURL(_ url: URL) -> String? {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.host?.isEmpty == false else { return nil }
        components.query = nil
        components.fragment = nil
        components.user = nil
        components.password = nil
        return components.string
    }
}
