import Foundation

public protocol EndpointProbing: Sendable {
    func check(_ endpoint: WatchdogEndpoint) async -> EndpointProbeOutcome
}

public final class URLEndpointProber: EndpointProbing, @unchecked Sendable {
    private let session: URLSession
    private let now: @Sendable () -> SuspendingClock.Instant
    private let sleep: @Sendable (Duration) async throws -> Void

    public init(
        now: @escaping @Sendable () -> SuspendingClock.Instant = { SuspendingClock.now },
        sleep: @escaping @Sendable (Duration) async throws -> Void = {
            try await Task.sleep(for: $0, clock: .suspending)
        }
    ) {
        let config = URLSessionConfiguration.ephemeral
        config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        config.urlCache = nil
        config.httpShouldSetCookies = false
        config.httpMaximumConnectionsPerHost = 4
        self.session = URLSession(configuration: config, delegate: RedirectBlockerDelegate(), delegateQueue: nil)
        self.now = now
        self.sleep = sleep
    }

    deinit {
        session.invalidateAndCancel()
    }

    public func check(_ endpoint: WatchdogEndpoint) async -> EndpointProbeOutcome {
        let trimmedURL = endpoint.urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard endpoint.isValidHTTPURL, let url = URL(string: trimmedURL) else {
            return makeOutcome(endpoint, urlString: endpoint.urlString, reachable: false, errorMessage: "URL 格式无效（需 http/https）")
        }

        let timeoutSec = endpoint.timeoutSec
        var request = URLRequest(
            url: url,
            cachePolicy: .reloadIgnoringLocalAndRemoteCacheData,
            timeoutInterval: TimeInterval(timeoutSec)
        )
        request.httpMethod = "GET"
        request.setValue("ZTERouterBar-Watchdog/1.0", forHTTPHeaderField: "User-Agent")
        request.setValue("*/*", forHTTPHeaderField: "Accept")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        request.setValue("close", forHTTPHeaderField: "Connection")

        let start = now()
        var elapsedMs: Int { durationMillis(start.duration(to: now())) }

        do {
            let response = try await fetchResponseWithHardTimeout(request: request, timeoutSec: timeoutSec)
            guard let http = response as? HTTPURLResponse else {
                return makeOutcome(endpoint, urlString: trimmedURL, reachable: false, elapsedMs: elapsedMs, errorMessage: "非 HTTP 响应")
            }
            if let gatewayError = Self.failureMessage(forStatusCode: http.statusCode) {
                return makeOutcome(endpoint, urlString: trimmedURL, reachable: false, statusCode: http.statusCode, elapsedMs: elapsedMs, errorMessage: gatewayError)
            }
            return makeOutcome(endpoint, urlString: trimmedURL, reachable: true, statusCode: http.statusCode, elapsedMs: elapsedMs)
        } catch is ProbeTimeoutError {
            return makeOutcome(endpoint, urlString: trimmedURL, reachable: false, elapsedMs: elapsedMs, errorMessage: "请求超时 (\(timeoutSec)s)")
        } catch {
            return makeOutcome(
                endpoint,
                urlString: trimmedURL,
                reachable: false,
                elapsedMs: elapsedMs,
                errorMessage: error.localizedDescription,
                isLocalNetworkDown: Self.isLocalNetworkDownError(error)
            )
        }
    }

    /// True when the request failed because this Mac itself has no network (NSURLErrorNotConnectedToInternet).
    public static func isLocalNetworkDownError(_ error: Error) -> Bool {
        if let urlError = error as? URLError {
            return urlError.code == .notConnectedToInternet
        }
        let nsError = error as NSError
        return nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorNotConnectedToInternet
    }

    /// Enforces a hard suspending-clock ceiling so DNS or TLS stalls never exceed `endpoint.timeoutSec`
    /// while ignoring wall-clock time spent in macOS system sleep.
    private func fetchResponseWithHardTimeout(request: URLRequest, timeoutSec: Int) async throws -> URLResponse {
        let session = self.session
        let sleepFn = self.sleep
        return try await withThrowingTaskGroup(of: URLResponse.self) { group in
            group.addTask {
                let (_, response) = try await session.data(for: request)
                return response
            }
            group.addTask {
                try await sleepFn(.seconds(timeoutSec))
                throw ProbeTimeoutError()
            }
            guard let first = try await group.next() else {
                throw ProbeTimeoutError()
            }
            group.cancelAll()
            return first
        }
    }

    private func makeOutcome(
        _ endpoint: WatchdogEndpoint,
        urlString: String,
        reachable: Bool,
        statusCode: Int? = nil,
        elapsedMs: Int = 0,
        errorMessage: String? = nil,
        isLocalNetworkDown: Bool = false
    ) -> EndpointProbeOutcome {
        EndpointProbeOutcome(
            id: endpoint.id,
            name: endpoint.displayTitle,
            urlString: urlString,
            weight: endpoint.weight,
            reachable: reachable,
            statusCode: statusCode,
            elapsedMs: elapsedMs,
            errorMessage: errorMessage,
            isLocalNetworkDown: isLocalNetworkDown
        )
    }

    /// Interprets HTTP proxy/gateway failure codes (e.g. local gateway returning 502/504 when tunnel fails) as unreachable.
    public static func failureMessage(forStatusCode statusCode: Int) -> String? {
        switch statusCode {
        case 407:
            return "代理需要认证 (407)"
        case 502, 503, 504:
            return "网关/代理不可达 (HTTP \(statusCode))"
        default:
            return nil
        }
    }

    private func durationMillis(_ duration: Duration) -> Int {
        let comps = duration.components
        return Int(comps.seconds * 1000) + Int(comps.attoseconds / 1_000_000_000_000_000)
    }
}

private struct ProbeTimeoutError: Error {}

private final class RedirectBlockerDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        // Treat the immediate HTTP response (e.g. 301/302/204/200) as connectivity proof without chasing redirects.
        completionHandler(nil)
    }
}
