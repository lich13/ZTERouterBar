import Foundation
import Testing
@testable import ZTERouterCore

@Suite("Wired launch binding and router shutdown")
struct WiredLaunchAndShutdownTests {
    private static let zteUSB = WiredInterfaceIdentity(
        hardwareAddress: "00:00:5E:00:53:AA",
        bsdName: "en7",
        displayName: "ZTE Mobile Broadband"
    )

    private static let otherAdapter = WiredInterfaceIdentity(
        hardwareAddress: "00:00:5e:00:53:bb",
        bsdName: "en7",
        displayName: "USB 10/100 LAN"
    )

    private static let profiles = [
        RouterProfile(name: "Wi-Fi 路由 A", routerURLString: "http://192.168.0.1", wifiSSIDs: ["Pocket_5G"]),
        RouterProfile(
            name: "USB 路由 B",
            routerURLString: "http://192.168.8.1",
            wiredInterfaces: [WiredInterfaceIdentity(hardwareAddress: "00:00:5e:00:53:aa", bsdName: "en7", displayName: "ZTE Mobile Broadband")]
        )
    ]

    // MARK: - Profile model

    @Test("Profiles saved before wired binding decode with an empty list and round-trip the new field")
    func testLegacyProfileDecoding() throws {
        let id = UUID()
        let legacy = """
        [{"id":"\(id.uuidString)","name":"默认路由器","routerURLString":"http://192.168.8.1","wifiSSIDs":["Pocket_5G"],"hashPreference":"auto"}]
        """
        let decoded = try JSONDecoder().decode([RouterProfile].self, from: Data(legacy.utf8))
        #expect(decoded.count == 1)
        #expect(decoded[0].id == id)
        #expect(decoded[0].wifiSSIDs == ["Pocket_5G"])
        #expect(decoded[0].wiredInterfaces.isEmpty)

        var updated = decoded[0]
        updated.wiredInterfaces = [Self.zteUSB]
        let roundTrip = try JSONDecoder().decode(RouterProfile.self, from: JSONEncoder().encode(updated))
        #expect(roundTrip == updated)
    }

    @Test("Wired binding matches only by hardware address, case-insensitively")
    func testWiredMatchingUsesHardwareAddressOnly() {
        let profile = Self.profiles[1]
        #expect(profile.matches(wired: Self.zteUSB))
        // Same BSD name, different device: never matched.
        #expect(!profile.matches(wired: Self.otherAdapter))
        // No hardware address: never matched, even with the same BSD name.
        #expect(!profile.matches(wired: WiredInterfaceIdentity(hardwareAddress: "", bsdName: "en7")))
        #expect(WiredInterfaceIdentity(hardwareAddress: " ", bsdName: "en7").key == nil)
        #expect(Self.zteUSB.key == "00:00:5e:00:53:aa")
    }

    @Test("Joint matching prefers the Wi-Fi name, then a bound wired interface")
    func testJointProfileMatching() {
        let profiles = Self.profiles
        #expect(RouterProfileMatcher.match(ssid: "Pocket_5G", wired: [Self.zteUSB], in: profiles)?.name == "Wi-Fi 路由 A")
        #expect(RouterProfileMatcher.match(ssid: nil, wired: [Self.zteUSB], in: profiles)?.name == "USB 路由 B")
        #expect(RouterProfileMatcher.match(ssid: "Cafe", wired: [Self.zteUSB], in: profiles)?.name == "USB 路由 B")
        #expect(RouterProfileMatcher.match(ssid: nil, wired: [Self.otherAdapter], in: profiles) == nil)
        #expect(RouterProfileMatcher.match(ssid: nil, wired: [], in: profiles) == nil)
    }

    // MARK: - Launch trigger

    @Test("A bound wired link launches even with Wi-Fi off")
    func testWiredLinkLaunchesWithWiFiOff() {
        var suppressedSSID: String?
        var suppressedWired: [String] = []
        let outcome = WiFiTriggerPollPolicy.precheck(
            wifiOnlyLaunch: true,
            poweredOn: false,
            rawSSID: nil,
            profiles: Self.profiles,
            activeWired: [Self.zteUSB],
            suppressedSSID: &suppressedSSID,
            suppressedWiredKeys: &suppressedWired
        )
        #expect(outcome == .readyToLaunch)

        // An unbound adapter does not launch: the Wi-Fi path decides as before.
        let unbound = WiFiTriggerPollPolicy.precheck(
            wifiOnlyLaunch: true,
            poweredOn: false,
            rawSSID: nil,
            profiles: Self.profiles,
            activeWired: [Self.otherAdapter],
            suppressedSSID: &suppressedSSID,
            suppressedWiredKeys: &suppressedWired
        )
        #expect(unbound == .result(.terminal("Wi-Fi powered off, not launching")))
    }

    @Test("Quitting on a wired link holds until the link goes away")
    func testWiredQuitSuppressionLifecycle() {
        var suppressedSSID: String?
        var suppressedWired = ["00:00:5e:00:53:aa"]

        // Still plugged in: held.
        let held = WiFiTriggerPollPolicy.precheck(
            wifiOnlyLaunch: true,
            poweredOn: false,
            rawSSID: nil,
            profiles: Self.profiles,
            activeWired: [Self.zteUSB],
            suppressedSSID: &suppressedSSID,
            suppressedWiredKeys: &suppressedWired
        )
        #expect(held == .result(.terminal("Wi-Fi powered off, not launching")))
        #expect(suppressedWired == ["00:00:5e:00:53:aa"])

        // Unplugged: the hold is lifted.
        _ = WiFiTriggerPollPolicy.precheck(
            wifiOnlyLaunch: true,
            poweredOn: false,
            rawSSID: nil,
            profiles: Self.profiles,
            activeWired: [],
            suppressedSSID: &suppressedSSID,
            suppressedWiredKeys: &suppressedWired
        )
        #expect(suppressedWired.isEmpty)

        // Plugged back in: launches.
        let replugged = WiFiTriggerPollPolicy.precheck(
            wifiOnlyLaunch: true,
            poweredOn: false,
            rawSSID: nil,
            profiles: Self.profiles,
            activeWired: [Self.zteUSB],
            suppressedSSID: &suppressedSSID,
            suppressedWiredKeys: &suppressedWired
        )
        #expect(replugged == .readyToLaunch)
    }

    @Test("A Wi-Fi quit hold does not block a newly connected bound wired link")
    func testSSIDHoldDoesNotBlockWired() {
        var suppressedSSID: String? = "Pocket_5G"
        var suppressedWired: [String] = []
        let outcome = WiFiTriggerPollPolicy.precheck(
            wifiOnlyLaunch: true,
            poweredOn: true,
            rawSSID: "Pocket_5G",
            profiles: Self.profiles,
            activeWired: [Self.zteUSB],
            suppressedSSID: &suppressedSSID,
            suppressedWiredKeys: &suppressedWired
        )
        #expect(outcome == .readyToLaunch)
        #expect(suppressedSSID == "Pocket_5G")

        // Both held: the bound Wi-Fi keeps its existing roam-aware behaviour.
        var bothWired = ["00:00:5e:00:53:aa"]
        let bothHeld = WiFiTriggerPollPolicy.precheck(
            wifiOnlyLaunch: true,
            poweredOn: true,
            rawSSID: "Pocket_5G",
            profiles: Self.profiles,
            activeWired: [Self.zteUSB],
            suppressedSSID: &suppressedSSID,
            suppressedWiredKeys: &bothWired
        )
        #expect(bothHeld == .result(.retryBriefBurst("bound Wi-Fi, but user quit on it")))
    }

    @Test("Turning the launch mode off clears both quit holds")
    func testModeDisabledClearsWiredHold() {
        var suppressedSSID: String? = "Pocket_5G"
        var suppressedWired = ["00:00:5e:00:53:aa"]
        let outcome = WiFiTriggerPollPolicy.precheck(
            wifiOnlyLaunch: false,
            poweredOn: true,
            rawSSID: "Pocket_5G",
            profiles: Self.profiles,
            activeWired: [Self.zteUSB],
            suppressedSSID: &suppressedSSID,
            suppressedWiredKeys: &suppressedWired
        )
        #expect(outcome == .result(.terminal("mode disabled")))
        #expect(suppressedSSID == nil)
        #expect(suppressedWired.isEmpty)
    }

    @Test("evaluateStep launches on a bound wired link on the initial event")
    func testEvaluateStepLaunchesOnWired() {
        let t0 = ContinuousClock.now
        var policy = WiFiTriggerPollPolicy(startedAt: t0)
        var suppressedSSID: String?
        var suppressedWired: [String] = []
        var launches = 0
        let decision = policy.evaluateStep(
            wifiOnlyLaunch: true,
            poweredOn: false,
            rawSSID: nil,
            profiles: Self.profiles,
            activeWired: [Self.zteUSB],
            suppressedSSID: &suppressedSSID,
            suppressedWiredKeys: &suppressedWired,
            isInitialEvent: true,
            now: t0,
            performLaunch: {
                launches += 1
                return "bound wired, launched app"
            }
        )
        #expect(decision == .finish("bound wired, launched app"))
        #expect(launches == 1)
    }

    // MARK: - Shutdown

    @Test("shutdownDevice logs in, then posts SHUTDOWN_DEVICE with an AD token")
    func testShutdownPostsCommand() async throws {
        let transport = ShutdownMockTransport()
        let client = ZTERouterClient(
            config: try RouterEndpointConfig(baseURLString: "http://192.168.8.1"),
            password: "demo-password",
            transport: transport
        )
        try await client.shutdownDevice()

        let posts = await transport.postedForms
        #expect(posts.map { $0["goformId"] ?? "" } == ["LOGIN", "SHUTDOWN_DEVICE"])
        let shutdownForm = try #require(posts.last)
        let adToken = shutdownForm["AD"] ?? ""
        #expect(adToken.count == 64)
        #expect(shutdownForm["isTest"] == "false")
    }

    @Test("shutdownDevice re-logs in and retries once when the session was kicked before the POST")
    func testShutdownRetriesAfterCommandFailure() async throws {
        let transport = ShutdownMockTransport(failFirstShutdown: true)
        let client = ZTERouterClient(
            config: try RouterEndpointConfig(baseURLString: "http://192.168.8.1"),
            password: "demo-password",
            transport: transport
        )
        try await client.shutdownDevice()

        let posts = await transport.postedForms.map { $0["goformId"] ?? "" }
        #expect(posts == ["LOGIN", "SHUTDOWN_DEVICE", "LOGIN", "SHUTDOWN_DEVICE"])
    }

    @Test("shutdownDevice surfaces a second command failure")
    func testShutdownSurfacesRepeatedFailure() async throws {
        let transport = ShutdownMockTransport(failFirstShutdown: true, failEveryShutdown: true)
        let client = ZTERouterClient(
            config: try RouterEndpointConfig(baseURLString: "http://192.168.8.1"),
            password: "demo-password",
            transport: transport
        )
        await #expect(throws: ZTERouterError.commandFailed(goformId: "SHUTDOWN_DEVICE", result: "failure")) {
            try await client.shutdownDevice()
        }
        let shutdownPosts = await transport.postedForms.filter { $0["goformId"] == "SHUTDOWN_DEVICE" }
        #expect(shutdownPosts.count == 2)
    }

    @Test("Persisted error text never carries the router's raw response body")
    func testLogSafeDescriptionDropsRawBody() {
        let raw = ZTERouterError.invalidResponse("<html>session=fixture-token</html>")
        #expect(!raw.logSafeDescription.contains("fixture-token"))
        #expect(raw.logSafeDescription.contains("无法解析"))
        let failed = ZTERouterError.commandFailed(goformId: "SHUTDOWN_DEVICE", result: "failure")
        #expect(failed.logSafeDescription == failed.errorDescription)
    }
}

/// Minimal router stand-in for the power-off command: login state, version/AD fields and goform results.
private actor ShutdownMockTransport: HTTPTransport {
    private(set) var postedForms: [[String: String]] = []
    private var loggedIn = false
    private var pendingShutdownFailure: Bool
    private let failEveryShutdown: Bool

    init(failFirstShutdown: Bool = false, failEveryShutdown: Bool = false) {
        self.pendingShutdownFailure = failFirstShutdown
        self.failEveryShutdown = failEveryShutdown
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let url = request.url!
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!

        if request.httpMethod == "GET" {
            let comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
            let cmd = comps?.queryItems?.first(where: { $0.name == "cmd" })?.value ?? ""
            var payload: [String: Any] = [:]
            for key in cmd.split(separator: ",").map(String.init) {
                switch key {
                case "loginfo": payload[key] = loggedIn ? "ok" : ""
                case "wa_inner_version": payload[key] = "BD_FLYMODEMMU5120V1.0.1B12"
                case "cr_version": payload[key] = ""
                case "RD": payload[key] = "MOCK_RD_123"
                case "LD": payload[key] = "MOCK_LD_456"
                default: payload[key] = ""
                }
            }
            return (try JSONSerialization.data(withJSONObject: payload), response)
        }

        var form: [String: String] = [:]
        let body = String(data: request.httpBody ?? Data(), encoding: .utf8) ?? ""
        for pair in body.split(separator: "&") {
            let parts = pair.split(separator: "=", maxSplits: 1).map(String.init)
            if parts.count == 2 {
                form[parts[0]] = parts[1].removingPercentEncoding ?? parts[1]
            }
        }
        postedForms.append(form)

        let result: String
        switch form["goformId"] ?? "" {
        case "LOGIN":
            loggedIn = true
            result = "0"
        case "SHUTDOWN_DEVICE":
            if pendingShutdownFailure || failEveryShutdown {
                pendingShutdownFailure = false
                loggedIn = false
                result = "failure"
            } else {
                loggedIn = false
                result = "success"
            }
        default:
            result = "success"
        }
        return (try JSONSerialization.data(withJSONObject: ["result": result]), response)
    }
}
