import Foundation
import SystemConfiguration

public protocol EndpointProbing: Sendable {
    func check(_ endpoint: WatchdogEndpoint) async -> EndpointProbeOutcome
}

/// Sends every probe through the local Bettbox proxy, whether or not the system proxy is switched on, so the
/// result reflects the policy group Bettbox routes that host to.
public final class URLEndpointProber: EndpointProbing, @unchecked Sendable {
    public static let bettboxProxyPort = 7890

    private let session: URLSession
    private let proxyPort: Int
    private let hasLocalNetwork: @Sendable () -> Bool
    private let now: @Sendable () -> SuspendingClock.Instant
    private let sleep: @Sendable (Duration) async throws -> Void

    public init(
        proxyPort: Int = URLEndpointProber.bettboxProxyPort,
        hasLocalNetwork: @escaping @Sendable () -> Bool = URLEndpointProber.hasPrimaryNetworkInterface,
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
        config.connectionProxyDictionary = [
            kCFNetworkProxiesHTTPEnable: 1,
            kCFNetworkProxiesHTTPProxy: "127.0.0.1",
            kCFNetworkProxiesHTTPPort: proxyPort,
            kCFNetworkProxiesHTTPSEnable: 1,
            kCFNetworkProxiesHTTPSProxy: "127.0.0.1",
            kCFNetworkProxiesHTTPSPort: proxyPort
        ]
        self.proxyPort = proxyPort
        self.hasLocalNetwork = hasLocalNetwork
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
                return makeFailure(endpoint, urlString: trimmedURL, statusCode: http.statusCode, elapsedMs: elapsedMs, errorMessage: gatewayError)
            }
            return makeOutcome(endpoint, urlString: trimmedURL, reachable: true, statusCode: http.statusCode, elapsedMs: elapsedMs)
        } catch is ProbeTimeoutError {
            return makeFailure(endpoint, urlString: trimmedURL, elapsedMs: elapsedMs, errorMessage: "请求超时 (\(timeoutSec)s)")
        } catch {
            return makeFailure(endpoint, urlString: trimmedURL, elapsedMs: elapsedMs, errorMessage: error.localizedDescription, error: error)
        }
    }

    /// Probes only ever connect to loopback, so an unplugged network shows up as a proxy timeout or 502 and has
    /// to be looked up separately; "Bettbox is not running" is the proxy port refusing the connection.
    private func makeFailure(
        _ endpoint: WatchdogEndpoint,
        urlString: String,
        statusCode: Int? = nil,
        elapsedMs: Int,
        errorMessage: String,
        error: Error? = nil
    ) -> EndpointProbeOutcome {
        var issue: ProbeLocalIssue?
        if error.map(Self.isLocalNetworkDownError) == true || !hasLocalNetwork() {
            issue = .networkDown
        } else if error != nil, !Self.isListening(onLoopbackPort: proxyPort) {
            issue = .proxyNotRunning
        }
        return makeOutcome(
            endpoint,
            urlString: urlString,
            reachable: false,
            statusCode: statusCode,
            elapsedMs: elapsedMs,
            errorMessage: issue?.displayName ?? errorMessage,
            localIssue: issue
        )
    }

    /// Bettbox's TUN is only a route, not a system network service, so it does not show up here and cannot hide
    /// an unplugged link the way the routing table would.
    public static let hasPrimaryNetworkInterface: @Sendable () -> Bool = {
        ["State:/Network/Global/IPv4", "State:/Network/Global/IPv6"].contains {
            SCDynamicStoreCopyValue(nil, $0 as CFString) != nil
        }
    }

    /// Checked directly because CFNetwork reports a refused proxy and a CONNECT that failed behind it alike.
    private static func isListening(onLoopbackPort port: Int) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return true }
        defer { close(fd) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(port).bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        return result == 0 || errno != ECONNREFUSED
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
        localIssue: ProbeLocalIssue? = nil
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
            localIssue: localIssue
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
