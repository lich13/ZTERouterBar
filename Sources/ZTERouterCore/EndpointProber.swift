import Foundation
import Network
import os
import SystemConfiguration

public protocol EndpointProbing: Sendable {
    func check(_ endpoint: WatchdogEndpoint) async -> EndpointProbeOutcome
}

/// Sends every probe through the local Bettbox proxy, whether or not the system proxy is switched on, so the
/// result reflects the policy group Bettbox routes that host to. Like Bettbox's own node test, every probe is a HEAD
/// request on a new connection that is closed afterwards: a kept-alive connection dies with the WAN link it was opened
/// on, and probes reusing it keep timing out long after the network is back.
public final class URLEndpointProber: EndpointProbing, @unchecked Sendable {
    public static let bettboxProxyPort = 7890

    private static let userAgent = "ZTERouterBar-Watchdog/1.0"

    private let sessionConfiguration: URLSessionConfiguration
    private let connectionQueue = DispatchQueue(label: "com.zte.routerbar.probe")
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
        self.sessionConfiguration = config
        self.now = now
        self.sleep = sleep
    }

    public func check(_ endpoint: WatchdogEndpoint) async -> EndpointProbeOutcome {
        let trimmedURL = endpoint.urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard endpoint.isValidHTTPURL, let url = URL(string: trimmedURL) else {
            return makeOutcome(endpoint, urlString: endpoint.urlString, reachable: false, errorMessage: "URL 格式无效（需 http/https）")
        }

        let timeoutSec = endpoint.timeoutSec
        let start = now()
        var elapsedMs: Int { durationMillis(start.duration(to: now())) }

        do {
            let statusCode = try await fetchStatusCodeWithHardTimeout(url: url, timeoutSec: timeoutSec)
            if let gatewayError = Self.failureMessage(forStatusCode: statusCode) {
                return makeFailure(endpoint, urlString: trimmedURL, statusCode: statusCode, elapsedMs: elapsedMs, errorMessage: gatewayError)
            }
            return makeOutcome(endpoint, urlString: trimmedURL, reachable: true, statusCode: statusCode, elapsedMs: elapsedMs)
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
    private func fetchStatusCodeWithHardTimeout(url: URL, timeoutSec: Int) async throws -> Int {
        let sleepFn = self.sleep
        return try await withThrowingTaskGroup(of: Int.self) { group in
            group.addTask {
                if url.scheme?.lowercased() == "http" {
                    return try await self.plainHTTPStatusCode(url: url)
                }
                return try await self.httpsStatusCode(url: url, timeoutSec: timeoutSec)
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

    /// Talks to the proxy port directly because URLSession upgrades hosts on the system's HSTS list (both presets)
    /// to HTTPS, which costs a TLS handshake (7-10 KB) per new connection. A node that cannot be dialed answers 502.
    private func plainHTTPStatusCode(url: URL) async throws -> Int {
        // Credentials and fragments must not go into the request line.
        var target = URLComponents(url: url, resolvingAgainstBaseURL: false)
        target?.user = nil
        target?.password = nil
        target?.fragment = nil
        guard let host = url.host, let requestTarget = target?.string,
              let port = NWEndpoint.Port(rawValue: UInt16(clamping: proxyPort)) else {
            throw NotHTTPResponseError()
        }
        let authority = url.port.map { "\(host):\($0)" } ?? host
        let request = """
        HEAD \(requestTarget) HTTP/1.1\r
        Host: \(authority)\r
        User-Agent: \(Self.userAgent)\r
        Accept: */*\r
        Connection: close\r
        \r

        """
        let connection = NWConnection(host: "127.0.0.1", port: port, using: .tcp)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let pending = OSAllocatedUnfairLock<CheckedContinuation<Int, any Error>?>(initialState: continuation)
                let finish: @Sendable (Result<Int, any Error>) -> Void = { result in
                    guard let continuation = pending.withLock({ slot in
                        defer { slot = nil }
                        return slot
                    }) else { return }
                    connection.stateUpdateHandler = nil
                    connection.cancel()
                    continuation.resume(with: result)
                }
                connection.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        connection.send(content: Data(request.utf8), completion: .contentProcessed { error in
                            if let error { finish(.failure(error)) }
                        })
                        // "HTTP/1.1 204" is all that is needed.
                        connection.receive(minimumIncompleteLength: 12, maximumLength: 4096) { data, _, _, error in
                            let head = String(decoding: (data ?? Data()).prefix(12), as: UTF8.self)
                            if head.hasPrefix("HTTP/1."), let statusCode = Int(head.dropFirst(9)) {
                                finish(.success(statusCode))
                            } else {
                                finish(.failure(error ?? NotHTTPResponseError()))
                            }
                        }
                    case let .waiting(error), let .failed(error):
                        finish(.failure(error))
                    case .cancelled:
                        finish(.failure(CancellationError()))
                    default:
                        break
                    }
                }
                connection.start(queue: connectionQueue)
            }
        } onCancel: {
            connection.cancel()
        }
    }

    /// A session of its own per probe, since connections are pooled per session.
    private func httpsStatusCode(url: URL, timeoutSec: Int) async throws -> Int {
        var request = URLRequest(
            url: url,
            cachePolicy: .reloadIgnoringLocalAndRemoteCacheData,
            timeoutInterval: TimeInterval(timeoutSec)
        )
        request.httpMethod = "HEAD"
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("*/*", forHTTPHeaderField: "Accept")

        let session = URLSession(configuration: sessionConfiguration, delegate: RedirectBlockerDelegate(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (_, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw NotHTTPResponseError() }
        return http.statusCode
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

private struct NotHTTPResponseError: LocalizedError {
    var errorDescription: String? { "非 HTTP 响应" }
}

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
