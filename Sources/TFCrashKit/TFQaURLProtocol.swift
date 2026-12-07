import Foundation

/// Captures HTTP traffic while a QA session is recording.
///
/// # Why `URLProtocol` and not swizzling
///
/// `URLProtocol` is the API Apple provides for exactly this, and it is the one every HTTP
/// debugging tool uses. Swizzling `URLSession` internals would break on an OS update; this is
/// documented behaviour that has worked since iOS 7.
///
/// # The re-entrancy problem, and how it is handled
///
/// A `URLProtocol` that issues its own request would be intercepted by itself, forever. The
/// guard is `handledKey`: the replayed request carries a property that makes `canInit` return
/// false. Every interceptor has this bug once; this one has the test for it.
///
/// # What it does not see
///
/// A session built with an explicit `URLSessionConfiguration` does not consult the global
/// protocol list. Hosts that use one must call `TFQaURLProtocol.install(into:)`. `URLSession.shared`
/// and anything on `.default` are covered by `registerGlobally()`.
///
/// # Cost when idle
///
/// `canInit` is one atomic read of a flag that is false unless a recording is running. It is
/// registered for the life of the process because registering it at Start Session would miss
/// every request already in flight — and because `URLProtocol.registerClass` mid-flight is
/// exactly the sort of thing that behaves differently under load.
public final class TFQaURLProtocol: URLProtocol {

    /// Set by the bootstrap as recordings start and stop. Read on every request.
    ///
    /// `nonisolated(unsafe)` and not a lock: this is a single boolean read on the hot path of
    /// every HTTP request in the app, and a torn read of a Bool costs one mis-recorded request
    /// at the exact moment a recording starts or ends.
    nonisolated(unsafe) static var isRecording = false

    /// Supplied by the bootstrap. Called on a background queue.
    nonisolated(unsafe) static var sink: ((TFQaHttpExchange) -> Void)?

    private static let handledKey = "io.github.minaghalii.tfcrash.qa.handled"

    /// Whether [request] is one this class re-issued itself. Performance timing skips these: the
    /// app's own request is already being timed, and counting the copy would count it twice.
    static func isInternalRequest(_ request: URLRequest) -> Bool {
        URLProtocol.property(forKey: handledKey, in: request) != nil
    }

    /// Response bodies larger than this are reported by size and not by content. The shared
    /// core caps them again from the policy; this is the "do not hold 40 MB of video in memory
    /// on a driver's phone" limit, which is a different concern.
    private static let maxCapturedBodyBytes = 1 * 1024 * 1024

    // Not `task`: URLProtocol already declares one, and shadowing it with a stored
    // property is a compile error rather than a subtle bug, fortunately.
    private var proxyTask: URLSessionDataTask?
    private var responseData = Data()
    private var startedAt = Date()
    private var capturedResponse: HTTPURLResponse?

    private lazy var session: URLSession = {
        // A configuration with no protocol classes: the replayed request must not re-enter this
        // class, and belt-and-braces with `handledKey` is worth it for something that would
        // otherwise hang the app in an infinite loop.
        let configuration = URLSessionConfiguration.default
        configuration.protocolClasses = []
        return URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
    }()

    // ---------------------------------------------------------------- installation

    /// Registers globally. Call once, at startup.
    public static func registerGlobally() {
        URLProtocol.registerClass(TFQaURLProtocol.self)
    }

    public static func unregisterGlobally() {
        URLProtocol.unregisterClass(TFQaURLProtocol.self)
    }

    /// Inserts into a session configuration the host builds itself.
    ///
    /// Required for anything that does not use `URLSession.shared`, which in practice is most
    /// networking layers — Alamofire, and any hand-rolled client with a custom timeout.
    public static func install(into configuration: URLSessionConfiguration) {
        var classes = configuration.protocolClasses ?? []
        guard !classes.contains(where: { $0 == TFQaURLProtocol.self }) else { return }
        classes.insert(TFQaURLProtocol.self, at: 0)
        configuration.protocolClasses = classes
    }

    // ---------------------------------------------------------------- URLProtocol

    public override class func canInit(with request: URLRequest) -> Bool {
        guard isRecording else { return false }
        guard URLProtocol.property(forKey: handledKey, in: request) == nil else { return false }
        guard let scheme = request.url?.scheme?.lowercased() else { return false }
        return scheme == "http" || scheme == "https"
    }

    public override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    public override func startLoading() {
        startedAt = Date()

        guard let mutable = (request as NSURLRequest).mutableCopy() as? NSMutableURLRequest else {
            client?.urlProtocol(self, didFailWithError: URLError(.unknown))
            return
        }
        URLProtocol.setProperty(true, forKey: Self.handledKey, in: mutable)

        proxyTask = session.dataTask(with: mutable as URLRequest)
        proxyTask?.resume()
    }

    public override func stopLoading() {
        proxyTask?.cancel()
        proxyTask = nil
    }

    // ---------------------------------------------------------------- recording

    private func publish(error: Error?) {
        guard let sink = Self.sink else { return }

        let response = capturedResponse
        let headers = (response?.allHeaderFields as? [String: String]) ?? [:]
        let requestHeaders = request.allHTTPHeaderFields ?? [:]

        // `URLRequest.httpBody` is nil when the body was set as a stream — an upload, or a
        // multipart form. Reading the stream here would consume it and break the request, so the
        // body is reported as unavailable rather than half-read. The shared core renders that as
        // "not readable", which is the truth.
        let requestBody = request.httpBody

        let captured = responseData.count <= Self.maxCapturedBodyBytes ? responseData : nil

        sink(
            TFQaHttpExchange(
                method: request.httpMethod ?? "GET",
                url: request.url?.absoluteString ?? "",
                statusCode: response?.statusCode,
                durationMs: Int64(Date().timeIntervalSince(startedAt) * 1000),
                requestHeaders: requestHeaders,
                requestBody: requestBody,
                requestContentType: requestHeaders.first { $0.key.lowercased() == "content-type" }?.value,
                requestSizeBytes: Int64(requestBody?.count ?? -1),
                responseHeaders: headers,
                responseBody: captured,
                responseContentType: headers.first { $0.key.lowercased() == "content-type" }?.value,
                responseSizeBytes: Int64(responseData.count),
                error: error.map { ($0 as NSError).localizedDescription }
            )
        )
    }
}

extension TFQaURLProtocol: URLSessionDataDelegate {

    public func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        capturedResponse = response as? HTTPURLResponse
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        completionHandler(.allow)
    }

    public func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        // Forwarded to the client first, unconditionally. Whatever the recorder does with the
        // bytes, the host app's request must behave exactly as it would have without us.
        client?.urlProtocol(self, didLoad: data)
        if responseData.count <= Self.maxCapturedBodyBytes {
            responseData.append(data)
        }
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error {
            client?.urlProtocol(self, didFailWithError: error)
        } else {
            client?.urlProtocolDidFinishLoading(self)
        }
        publish(error: error)
    }

    public func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        // Let the client decide, exactly as it would have. Following it ourselves would hide the
        // redirect from the app's own delegate.
        client?.urlProtocol(self, wasRedirectedTo: request, redirectResponse: response)
        completionHandler(request)
    }
}
