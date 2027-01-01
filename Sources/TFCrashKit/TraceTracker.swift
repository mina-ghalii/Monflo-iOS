import Foundation
import ObjectiveC

/// The shared core, as request tracing needs it. `CrashBootstrap` finds it with
/// `core as? TraceBridge`, like performance and analytics.
public protocol TraceBridge: AnyObject {
    /// The hosts whose requests are traced (configured per environment in the portal). Empty
    /// without consent.
    var traceHosts: [String] { get }

    /// The trace headers to add to a request before it is sent. Empty means "send it unchanged",
    /// which is the answer for every host that is not on the environment's list.
    func traceHeaders(url: String, traceparent: String?, baggage: String?) -> [String: String]

    /// The request finished. `statusCode` is 0 when there was no answer.
    func traceFinished(
        method: String, url: String, traceparent: String?, statusCode: Int,
        error: String?, durationMs: Int64, saveHeader: String?
    )
}

/// Adds `traceparent` and `baggage: monflo.sid=…` to the app's own API requests in every session,
/// so the backend's log lines can be put next to what the person did.
///
/// It uses the `resume` hook `PerfNetworkTracker` installs and replaces the task's request just
/// before it starts, instead of sending the request itself as the QA recorder does: the app's
/// session, delegate, certificate pinning and sign-in are not involved at all. If a future system
/// no longer lets the request be replaced, requests go out without headers and nothing else changes.
///
/// Only http(s) hosts on the environment's list, only with consent. The body, the query and the
/// other headers are never read.
enum TraceTracker {

    nonisolated(unsafe) static weak var bridge: TraceBridge?

    private nonisolated(unsafe) static var key: UInt8 = 0
    private static let setRequest = NSSelectorFromString("setCurrentRequest:")

    private final class Observation {
        var kvo: NSKeyValueObservation?
    }

    /// On every `resume`, on the caller's thread.
    static func willResume(_ task: URLSessionTask) {
        guard let bridge,
              // Set on the first resume; a task can be suspended and resumed again.
              objc_getAssociatedObject(task, &key) == nil,
              task.state == .suspended,
              let request = task.currentRequest ?? task.originalRequest,
              let url = request.url,
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              !QaURLProtocol.isInternalRequest(request),
              task.responds(to: setRequest)
        else { return }

        let address = PerfNetworkTracker.metadataURL(url) ?? ""
        let headers = bridge.traceHeaders(
            url: address,
            traceparent: request.value(forHTTPHeaderField: "traceparent"),
            baggage: request.value(forHTTPHeaderField: "baggage")
        )
        guard !headers.isEmpty else { return }

        var traced = request
        headers.forEach { traced.setValue($0.value, forHTTPHeaderField: $0.key) }
        task.perform(setRequest, with: traced as NSURLRequest)

        let traceparent = traced.value(forHTTPHeaderField: "traceparent")
        let method = request.httpMethod ?? "GET"
        let started = CFAbsoluteTimeGetCurrent()
        let observation = Observation()
        objc_setAssociatedObject(task, &key, observation, .OBJC_ASSOCIATION_RETAIN)
        observation.kvo = task.observe(\.state, options: [.new]) { [weak observation] task, _ in
            guard task.state == .completed, let kvo = observation?.kvo else { return }
            observation?.kvo = nil
            kvo.invalidate()

            // The app cancelled it: not an outcome.
            if (task.error as? URLError)?.code == .cancelled { return }
            let response = task.error == nil ? task.response as? HTTPURLResponse : nil
            Self.bridge?.traceFinished(
                method: method,
                url: address,
                traceparent: traceparent,
                statusCode: response?.statusCode ?? 0,
                error: task.error.map { "\(($0 as NSError).domain) \(($0 as NSError).code)" },
                durationMs: Int64(max(0, CFAbsoluteTimeGetCurrent() - started) * 1000),
                saveHeader: response?.value(forHTTPHeaderField: "X-Monflo-Save")
            )
        }
    }
}
