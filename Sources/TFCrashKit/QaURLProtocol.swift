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
/// protocol list. Hosts that use one must call `QaURLProtocol.install(into:)`. `URLSession.shared`
/// and anything on `.default` are covered by `registerGlobally()`.
///
/// # Cost when idle
///
/// `canInit` is one atomic read of a flag that is false unless a recording is running. It is
/// registered for the life of the process because registering it at Start Session would miss
/// every request already in flight — and because `URLProtocol.registerClass` mid-flight is
/// exactly the sort of thing that behaves differently under load.
public final class QaURLProtocol: URLProtocol {

    /// Set by the bootstrap as recordings start and stop. Read on every request.
    ///
    /// `nonisolated(unsafe)` and not a lock: this is a single boolean read on the hot path of
    /// every HTTP request in the app, and a torn read of a Bool costs one mis-recorded request
    /// at the exact moment a recording starts or ends.
    nonisolated(unsafe) static var isRecording = false

    /// Supplied by the bootstrap. Called on a background queue.
    nonisolated(unsafe) static var sink: ((QaHttpExchange) -> Void)?

    /// Supplied by the bootstrap: the trace headers to set on a request before it is re-issued.
    /// Nil, or an empty result, sends the request unchanged.
    nonisolated(unsafe) static var traceHeaders: ((URLRequest) -> [String: String])?

    /// Sets [traceHeaders] on the request about to be sent. The recorded exchange reads its
    /// headers back from this same request, so the trace id it carries is the one that was sent.
    static func applyTraceHeaders(to request: NSMutableURLRequest) {
        guard let provider = traceHeaders else { return }
        for (name, value) in provider(request as URLRequest) {
            request.setValue(value, forHTTPHeaderField: name)
        }
    }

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

    /// Request bodies up to this size are read into memory before sending. `URLSession` hands a
    /// `URLProtocol` every body as a stream, and a stream can be sent once: a redirect or a 401
    /// needs it again, and CFNetwork spins forever on one that is already spent.
    static let maxBufferedRequestBytes = 20 * 1024 * 1024

    // Not `task`: URLProtocol already declares one, and shadowing it with a stored
    // property is a compile error rather than a subtle bug, fortunately.
    private var proxyTask: URLSessionDataTask?
    private var responseData = Data()
    private var startedAt = Date()
    private var capturedResponse: HTTPURLResponse?
    /// The request as re-issued, trace headers included. Nil until `startLoading`.
    private var sentRequest: URLRequest?
    /// The body as sent, when it could be read without breaking the request.
    private var requestBody: Data?
    /// Trace headers this class added, so a redirect to another host does not carry them along.
    private var addedHeaders: [String] = []
    /// The request was given back to the app's session; what this copy still reports is noise.
    private var handedBack = false
    /// A redirect waiting for the rest of its own answer. See `willPerformHTTPRedirection`.
    /// `answer` is what an app that refuses the redirect gets; nil means the request failed.
    private var heldRedirect: (next: URLRequest, response: HTTPURLResponse, answer: URLResponse?)?
    private var loadingThread: Thread?
    private var loadingModes: [String] = []
    /// A redirect's body is a line or two of HTML. Don't wait for a longer one.
    private static let maxRedirectBodyBytes = 64 * 1024
    private static let redirectDecisionSeconds: TimeInterval = 0.25

    /// Guards `stopped` and `proxyTask`: the body is read off the loading thread, so the app can
    /// cancel before there is a task to cancel.
    private let stateLock = NSLock()
    private var stopped = false

    private func makeSession() -> URLSession {
        // A configuration with no protocol classes: the replayed request must not re-enter this
        // class, and belt-and-braces with `handledKey` is worth it for something that would
        // otherwise hang the app in an infinite loop.
        let configuration = URLSessionConfiguration.default
        configuration.protocolClasses = []
        return URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
    }

    // ---------------------------------------------------------------- installation

    /// Registers globally. Call once, at startup.
    public static func registerGlobally() {
        URLProtocol.registerClass(QaURLProtocol.self)
    }

    public static func unregisterGlobally() {
        URLProtocol.unregisterClass(QaURLProtocol.self)
    }

    /// Inserts into a session configuration the host builds itself.
    ///
    /// Required for anything that does not use `URLSession.shared`, which in practice is most
    /// networking layers — Alamofire, and any hand-rolled client with a custom timeout.
    public static func install(into configuration: URLSessionConfiguration) {
        var classes = configuration.protocolClasses ?? []
        guard !classes.contains(where: { $0 == QaURLProtocol.self }) else { return }
        classes.insert(QaURLProtocol.self, at: 0)
        configuration.protocolClasses = classes
    }

    // ---------------------------------------------------------------- URLProtocol

    public override class func canInit(with request: URLRequest) -> Bool {
        guard isRecording else { return false }
        guard URLProtocol.property(forKey: handledKey, in: request) == nil else { return false }
        guard let scheme = request.url?.scheme?.lowercased() else { return false }
        guard scheme == "http" || scheme == "https" else { return false }
        // Too big to keep in memory, so it could not be sent a second time. Leave it alone: the
        // app's upload matters more than its row in the recording.
        if let length = declaredLength(of: request), length > maxBufferedRequestBytes { return false }
        return !leavesSignInToTheApp(request.url)
    }

    /// Servers that asked for a password or a client certificate. Only the app can answer, and only
    /// on a request of its own, so their requests are not recorded from then on.
    private static let signInLock = NSLock()
    private nonisolated(unsafe) static var signInServers = Set<String>()

    private static func server(of url: URL?) -> String {
        "\(url?.scheme ?? "")://\(url?.host ?? ""):\(url?.port ?? -1)".lowercased()
    }

    private static func leavesSignInToTheApp(_ url: URL?) -> Bool {
        signInLock.lock()
        defer { signInLock.unlock() }
        return signInServers.contains(server(of: url))
    }

    static func forgetSignInServers() {
        signInLock.lock()
        signInServers.removeAll()
        signInLock.unlock()
    }

    private static func declaredLength(of request: URLRequest) -> Int? {
        request.value(forHTTPHeaderField: "Content-Length").flatMap { Int($0) }
    }

    public override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    public override func startLoading() {
        startedAt = Date()
        loadingThread = Thread.current
        loadingModes = [RunLoop.Mode.default.rawValue] + [RunLoop.current.currentMode?.rawValue].compactMap { $0 }

        guard let mutable = (request as NSURLRequest).mutableCopy() as? NSMutableURLRequest else {
            client?.urlProtocol(self, didFailWithError: URLError(.unknown))
            return
        }
        URLProtocol.setProperty(true, forKey: Self.handledKey, in: mutable)
        Self.applyTraceHeaders(to: mutable)
        addedHeaders = (mutable.allHTTPHeaderFields ?? [:]).keys.filter { request.value(forHTTPHeaderField: $0) == nil }

        if let body = request.httpBody {
            requestBody = body
            send(mutable)
        } else if let stream = request.httpBodyStream, Self.declaredLength(of: request) != nil {
            // A body the app gave as `Data` (or a file) arrives here as a stream with a length.
            // Read off the loading thread: the app may be the one writing the other end.
            DispatchQueue.global(qos: .userInitiated).async { [self] in
                guard let body = Self.read(stream) else {
                    client?.urlProtocol(self, didFailWithError: stream.streamError ?? URLError(.requestBodyStreamExhausted))
                    return
                }
                requestBody = body
                mutable.httpBody = body
                send(mutable)
            }
        } else {
            // No body, or a stream of unknown length, which is sent as it is and not recorded.
            send(mutable)
        }
    }

    private func send(_ request: NSMutableURLRequest) {
        let request = request as URLRequest
        sentRequest = request
        let session = makeSession()
        let task = session.dataTask(with: request)
        stateLock.lock()
        let cancelled = stopped
        if !cancelled { proxyTask = task }
        stateLock.unlock()
        if cancelled {
            session.invalidateAndCancel()
            return
        }
        task.resume()
        // A session keeps its delegate (this object, and the response it holds) until it is
        // invalidated. Without this, every request of a recording stays in memory.
        session.finishTasksAndInvalidate()
    }

    static func read(_ stream: InputStream) -> Data? {
        stream.open()
        defer { stream.close() }
        var data = Data()
        var chunk = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let count = stream.read(&chunk, maxLength: chunk.count)
            if count < 0 { return nil }
            if count == 0 { return data }
            data.append(contentsOf: chunk[0..<count])
        }
    }

    private func scheduleRedirectReport() {
        guard let loadingThread else { return }
        perform(#selector(reportRedirect), on: loadingThread, with: nil, waitUntilDone: false, modes: loadingModes)
    }

    /// On the loading thread, where `stopLoading` runs too, so the two can't overlap.
    @objc private func reportRedirect() {
        guard let held = heldRedirect, !isStopped else { return }
        client?.urlProtocol(self, wasRedirectedTo: held.next, redirectResponse: held.response)
        perform(#selector(finishRefusedRedirect), with: nil, afterDelay: Self.redirectDecisionSeconds,
                inModes: loadingModes.map { RunLoop.Mode($0) })
    }

    /// An app that follows the redirect has this load stopped, usually within a millisecond. Sent any
    /// sooner, the rest can arrive just after that decision and be taken for the end of the request.
    @objc private func finishRefusedRedirect() {
        guard let held = heldRedirect, !isStopped else { return }
        guard let answer = held.answer else {
            client?.urlProtocol(self, didFailWithError: URLError(.clientCertificateRequired))
            return
        }
        client?.urlProtocol(self, didReceive: answer, cacheStoragePolicy: .notAllowed)
        if !responseData.isEmpty { client?.urlProtocol(self, didLoad: responseData) }
        client?.urlProtocolDidFinishLoading(self)
    }

    private var isStopped: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return stopped
    }

    public override func stopLoading() {
        stateLock.lock()
        stopped = true
        let task = proxyTask
        proxyTask = nil
        stateLock.unlock()
        task?.cancel()
    }

    // ---------------------------------------------------------------- recording

    private func publish(error: Error?) {
        guard let sink = Self.sink else { return }

        let response = capturedResponse
        let headers = (response?.allHeaderFields as? [String: String]) ?? [:]
        // The request that was sent, so a trace header added in `startLoading` is recorded.
        let requestHeaders = (sentRequest ?? request).allHTTPHeaderFields ?? [:]

        // Nil for a body of unknown length: the shared core renders that as "not readable".
        let body = (requestBody?.count ?? 0) <= Self.maxCapturedBodyBytes ? requestBody : nil
        let bodySize = requestBody?.count ?? Self.declaredLength(of: request) ?? (request.httpBodyStream == nil ? 0 : -1)

        let captured = responseData.count <= Self.maxCapturedBodyBytes ? responseData : nil

        sink(
            QaHttpExchange(
                method: request.httpMethod ?? "GET",
                url: request.url?.absoluteString ?? "",
                statusCode: response?.statusCode,
                durationMs: Int64(Date().timeIntervalSince(startedAt) * 1000),
                requestHeaders: requestHeaders,
                requestBody: body ?? (bodySize == 0 ? Data() : nil),
                requestContentType: requestHeaders.first { $0.key.lowercased() == "content-type" }?.value,
                requestSizeBytes: Int64(bodySize),
                responseHeaders: headers,
                responseBody: captured,
                responseContentType: headers.first { $0.key.lowercased() == "content-type" }?.value,
                responseSizeBytes: Int64(responseData.count),
                error: error.map { ($0 as NSError).localizedDescription }
            )
        )
    }
}

extension QaURLProtocol: URLSessionDataDelegate {

    public func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        capturedResponse = response as? HTTPURLResponse
        if heldRedirect == nil {
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        }
        completionHandler(.allow)
    }

    public func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        if heldRedirect != nil {
            responseData.append(data)
            if responseData.count > Self.maxRedirectBodyBytes { dataTask.cancel() }
            return
        }
        // Forwarded to the client first, unconditionally. Whatever the recorder does with the
        // bytes, the host app's request must behave exactly as it would have without us.
        client?.urlProtocol(self, didLoad: data)
        if responseData.count <= Self.maxCapturedBodyBytes {
            responseData.append(data)
        }
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard !handedBack else { return }
        if heldRedirect != nil, !isStopped {
            // The redirect did arrive, so a body that was cut short is no error for the app.
            publish(error: nil)
            scheduleRedirectReport()
            return
        }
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
        // The app's session performs the redirect, not this one: following it here as well sends
        // the request twice. The next hop comes back through `canInit` as a request of its own,
        // so it must not carry the "already handled" mark or trace headers meant for this host.
        let next = (request as NSURLRequest).mutableCopy() as! NSMutableURLRequest
        URLProtocol.removeProperty(forKey: Self.handledKey, in: next)
        addedHeaders.forEach { next.setValue(nil, forHTTPHeaderField: $0) }
        // Told to the app only once this answer is complete, all in one go. When the app follows the
        // redirect, URLSession drops what came with it and goes on. What comes later, after the app
        // decided, it takes for the end of the whole request: the app then gets the redirect itself,
        // or neither a response nor an error, which crashes `await session.data(for:)`.
        // When the app refuses the redirect, this response is what it asked for.
        capturedResponse = response
        heldRedirect = (next as URLRequest, response, response)
        completionHandler(nil)
    }

    /// The app's own delegate judges the server's certificate, so pinning holds during a recording.
    ///
    /// Only that kind of challenge can be passed on: for the others (a password, a client
    /// certificate) URLSession asks the app's delegate and then drops its answer, and the request
    /// would hang. Those requests go back to the app's own session instead ([handBack]).
    public func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust, let client else {
            // A password already in the URL or the keychain works here as it does without us.
            let stored = challenge.proposedCredential.map { $0.hasPassword || $0.identity != nil } ?? false
            if (stored && challenge.previousFailureCount == 0) || !handBack(challenge) {
                completionHandler(.performDefaultHandling, nil)
            } else {
                completionHandler(.cancelAuthenticationChallenge, nil)
            }
            return
        }
        let relay = QaChallengeRelay(completionHandler)
        client.urlProtocol(self, didReceive: URLAuthenticationChallenge(authenticationChallenge: challenge, sender: relay))
    }

    /// Has the app's session send this request itself, where its delegate can answer the challenge.
    ///
    /// Done as a redirect to the same address, the one way a `URLProtocol` can say "ask again".
    /// False when the request cannot be sent twice.
    private func handBack(_ challenge: URLAuthenticationChallenge) -> Bool {
        guard let url = request.url, request.httpBodyStream == nil || requestBody != nil,
              let redirect = HTTPURLResponse(url: url, statusCode: 307, httpVersion: "HTTP/1.1",
                                             headerFields: ["Location": url.absoluteString]) else { return false }
        handedBack = true
        Self.signInLock.lock()
        Self.signInServers.insert(Self.server(of: url))
        Self.signInLock.unlock()

        let next = (request as NSURLRequest).mutableCopy() as! NSMutableURLRequest
        if let requestBody { next.httpBody = requestBody }
        // For an app that refuses redirects: the server's answer, as it would have been without us.
        heldRedirect = (next as URLRequest, redirect, challenge.failureResponse)
        capturedResponse = challenge.failureResponse as? HTTPURLResponse
        publish(error: challenge.failureResponse == nil ? URLError(.clientCertificateRequired) : nil)
        scheduleRedirectReport()
        return true
    }

    public func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        needNewBodyStream completionHandler: @escaping (InputStream?) -> Void
    ) {
        // Only a body of unknown length gets here, and it is spent. Failing is what the app can
        // handle; an exhausted stream is what CFNetwork loops on.
        completionHandler(nil)
    }
}

/// Turns the answer to a relayed authentication challenge back into a completion handler call.
private final class QaChallengeRelay: NSObject, URLAuthenticationChallengeSender {
    typealias Completion = (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    private let lock = NSLock()
    private var completion: Completion?

    init(_ completion: @escaping Completion) { self.completion = completion }

    /// Once only: calling a URLSession completion handler twice is a crash.
    private func answer(_ disposition: URLSession.AuthChallengeDisposition, _ credential: URLCredential? = nil) {
        lock.lock()
        let completion = self.completion
        self.completion = nil
        lock.unlock()
        completion?(disposition, credential)
    }

    func use(_ credential: URLCredential, for challenge: URLAuthenticationChallenge) { answer(.useCredential, credential) }
    func continueWithoutCredential(for challenge: URLAuthenticationChallenge) { answer(.useCredential) }
    func cancel(_ challenge: URLAuthenticationChallenge) { answer(.cancelAuthenticationChallenge) }
    func performDefaultHandling(for challenge: URLAuthenticationChallenge) { answer(.performDefaultHandling) }
    func rejectProtectionSpaceAndContinue(with challenge: URLAuthenticationChallenge) { answer(.rejectProtectionSpace) }
}
