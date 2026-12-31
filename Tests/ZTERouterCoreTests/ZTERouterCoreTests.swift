import Foundation
import notify
import os
import Testing
@testable import ZTERouterCore

@Suite("ZTERouterCore Tests")
struct ZTERouterCoreTests {
    @Test("SHA-256 uppercase and login challenge match ZTE util.js")
    func testCrypto() {
        #expect(
            RouterCrypto.sha256Upper("abc")
                == "BA7816BF8F01CFEA414140DE5DAE2223B00361A396177A9CB410FF61F20015AD"
        )

        let pwHash = RouterCrypto.sha256Upper("demo-password")
        let challenge = RouterCrypto.computeLoginPassword(plainPassword: "demo-password", ld: "SALT123")
        #expect(challenge == RouterCrypto.sha256Upper(pwHash + "SALT123"))

        let adSha = RouterCrypto.computeAD(
            waInnerVersion: "BD_FLYMODEMMU5120V1.0.1B12",
            crVersion: "",
            rd: "RAND456",
            algorithm: .sha256
        )
        #expect(adSha == RouterCrypto.sha256Upper(RouterCrypto.sha256Upper("BD_FLYMODEMMU5120V1.0.1B12") + "RAND456"))

        let adMd5 = RouterCrypto.computeAD(
            waInnerVersion: "BD_MC801AV1.0.0",
            crVersion: "CR1",
            rd: "RD1",
            algorithm: .md5
        )
        #expect(adMd5.count == 32)
        #expect(adMd5 == adMd5.lowercased())

        #expect(
            ResolvedHashAlgorithm.resolve(waInnerVersion: "BD_FLYMODEMMU5120V1.0.1B12", preference: .auto) == .sha256
        )
        #expect(
            ResolvedHashAlgorithm.resolve(waInnerVersion: "BD_MC801AV1.0.0B01", preference: .auto) == .md5
        )
    }

    @Test("Profile normalization and Wi-Fi SSID auto-matching")
    func testProfileMatcher() {
        let normalized = RouterProfile.normalizeSSIDList(" Office_5G , office_5g, Home_WiFi \n Guest ")
        #expect(normalized == ["Office_5G", "Home_WiFi", "Guest"])

        let p1 = RouterProfile(name: "Pocket", routerURLString: "http://192.168.8.1", wifiSSIDs: ["Travel_5G", "Travel_24G"])
        let p2 = RouterProfile(name: "Home", routerURLString: "http://192.168.1.1", wifiSSIDs: ["HomeCPE"])

        #expect(RouterProfileMatcher.match(ssid: "travel_5g", in: [p1, p2])?.id == p1.id)
        #expect(RouterProfileMatcher.match(ssid: " HomeCPE ", in: [p1, p2])?.id == p2.id)
        #expect(RouterProfileMatcher.match(ssid: "UnknownWiFi", in: [p1, p2]) == nil)
        #expect(RouterProfileMatcher.match(ssid: nil, in: [p1, p2]) == nil)
    }

    @Test("Status parser combines radio counts, station_list, lan_station_list and hides bogus WIFI5 label")
    func testStatusAndStationCountParser() throws {
        let mu5120JSON1 = """
        {
          "wa_inner_version": "BD_FLYMODEMMU5120V1.0.1B12",
          "cr_version": "",
          "ppp_status": "ipv4_ipv6_connected",
          "wan_connect_status": "pdp_connected",
          "network_type": "SA",
          "network_provider": "CMCC",
          "mdm_mcc": "460",
          "mdm_mnc": "02",
          "wan_apn": "CMIOT5G",
          "wan_ipaddr": "10.0.0.2",
          "ipv6_wan_ipaddr": "2001:db8::2",
          "bandwidth": "100MHz",
          "Z5g_rsrp": "-76",
          "Z5g_rsrq": "-11",
          "Z5g_SINR": "22.0",
          "nr5g_cell_id": "151918002",
          "nr5g_pci": "297",
          "nr5g_action_channel": "504990",
          "nr5g_action_band": "n41",
          "pm_sensor_mdm": "41",
          "pm_sensor_pa1": "39",
          "wifi_chip_temp": "47"
        }
        """

        let mu5120JSON2 = """
        {
          "net_select": "Only_5G",
          "realtime_time": "20613",
          "battery_value": "100",
          "battery_charging": "2",
          "wifi_access_sta_num": "6",
          "wifi_chip1_ssid1_access_sta_num": "1",
          "wifi_chip2_ssid1_access_sta_num": "5"
        }
        """

        let stationListJSON = """
        {
          "station_list": [
            {"interfacetype": "WIFI5", "ip_addr": "192.168.8.47", "connect_time": "120", "ssid_index": "2", "mac_addr": "00:00:5E:00:53:01", "hostname": "device-1"},
            {"interfacetype": "WIFI5", "ip_addr": "192.168.8.48", "connect_time": "60", "ssid_index": "1", "mac_addr": "00:00:5E:00:53:02", "hostname": "device-2"}
          ]
        }
        """

        let lanStationListJSON = """
        {
          "lan_station_list": [
            {"interfacetype": "", "ip_addr": "192.168.8.50", "connect_time": "300", "ssid_index": "", "mac_addr": "00:00:5E:00:53:03", "hostname": "wired-1"}
          ]
        }
        """

        let snap = try RouterStatusParser.parse(jsonDataList: [
            Data(mu5120JSON1.utf8),
            Data(mu5120JSON2.utf8),
            Data(stationListJSON.utf8),
            Data(lanStationListJSON.utf8)
        ])

        #expect(snap.connectionState.isConnected)
        #expect(snap.is5GSA)
        #expect(snap.bandSummary == "n41(100MHz)")
        #expect(snap.nrCells.count == 1)
        #expect(snap.nrCells[0].pci == "297")
        #expect(snap.nrCells[0].band == "n41")
        #expect(snap.wifiAccessStationCount == 6)
        #expect(snap.wifi24GCount == 1)
        #expect(snap.wifi5GCount == 5)
        #expect(snap.wirelessDeviceCount == 6)
        #expect(snap.wiredDeviceCount == 1)
        #expect(snap.totalConnectedDevices == 7)
        #expect(snap.wifiStations.count == 2)
        #expect(snap.wifiStations[0].deviceKind == .wireless)
        #expect(snap.wifiStations[0].displayConnectionType == "无线 Wi-Fi")
        #expect(snap.lanStations.count == 1)
        #expect(snap.lanStations[0].deviceKind == .wired)
        #expect(snap.lanStations[0].displayConnectionType == "有线 / USB")
    }

    @Test("Status parser parses LTE CA + NSA cells and filters invalid sensors")
    func testLTECAParser() throws {
        let lteJSON = """
        {
          "wa_inner_version": "BD_MC888V1.0",
          "network_type": "ENDC",
          "wan_lte_ca": "ca_activated",
          "lte_pci": "1A",
          "lte_ca_pcell_band": "3",
          "lte_ca_pcell_freq": "1525",
          "lte_ca_pcell_bandwidth": "20MHz",
          "lte_rsrp_1": "-85",
          "lte_snr_1": "15.0",
          "lte_rsrq": "-9",
          "lte_multi_ca_scell_info": "1,2B,2,1,300,15.0;",
          "lte_multi_ca_scell_sig_info": "-90.0,-8.0,12.5,0,2;",
          "nr5g_pci": "64",
          "nr5g_action_channel": "639936",
          "nr5g_action_nsa_band": "78",
          "5g_rx0_rsrp": "-82",
          "Z5g_SINR": "18.5",
          "pm_sensor_ambient": "-273"
        }
        """

        let snap = try RouterStatusParser.parse(jsonDataList: [Data(lteJSON.utf8)])
        #expect(snap.isLTE)
        #expect(snap.is5GNSA)
        #expect(snap.isLTECarrierAggregationActive)
        #expect(snap.lteCells.count == 2)
        #expect(snap.lteCells[0].pci == "26")
        #expect(snap.lteCells[0].band == "B3")
        #expect(snap.lteCells[1].pci == "43")
        #expect(snap.lteCells[1].band == "B1")
        #expect(snap.nrCells.count == 1)
        #expect(snap.nrCells[0].band == "n78")
        #expect(snap.temperatures.isEmpty)
    }

    @Test("Client sends multi_data=1 on loginfo, queries station_list individually, and recovers from kicked session on reconnect")
    func testClientKickedSessionRecoveryAndReconnect() async throws {
        let transport = MockTransport(simulateKickedOutBeforeDisconnect: true, simulateDuplicateUntilLogout: true)
        let config = try RouterEndpointConfig(baseURLString: "http://192.168.8.1", hashPreference: .auto)
        let client = ZTERouterClient(config: config, password: "fixture-password", transport: transport)

        await #expect(throws: ZTERouterError.duplicateUser) {
            _ = try await client.fetchStatus(reclaimIfDuplicate: false)
        }

        let finalState = try await client.reconnectInternet(pauseBetweenDisconnectAndConnect: .milliseconds(10))
        #expect(finalState.isConnected)

        let snap = try await client.fetchStatus()
        #expect(snap.wirelessDeviceCount == 6)
        #expect(snap.wifiStations.count == 2)
        #expect(snap.wiredDeviceCount == 1)
        #expect(snap.totalConnectedDevices == 7)

        let captured = await transport.capturedRequests
        for req in captured {
            #expect(req.value(forHTTPHeaderField: "Referer") == "http://192.168.8.1/index.html")
            #expect(req.value(forHTTPHeaderField: "Origin") == "http://192.168.8.1")
        }

        let loginfoQueries = captured.filter {
            $0.httpMethod == "GET" && ($0.url?.absoluteString.contains("cmd=loginfo") ?? false)
        }
        #expect(!loginfoQueries.isEmpty)
        for q in loginfoQueries {
            #expect(q.url?.absoluteString.contains("multi_data=1") == true)
        }

        let stationQueries = captured.filter {
            $0.httpMethod == "GET" && ($0.url?.absoluteString.contains("cmd=station_list") ?? false)
        }
        #expect(stationQueries.count == 1)
        #expect(!(stationQueries[0].url?.absoluteString.contains("multi_data=1") ?? true))

        // Background poll skips `station_list` and `lan_station_list` while keeping `wifi_access_sta_num`,
        // and is a single merged request that carries `loginfo` itself.
        let bgSnap = try await client.fetchStatus(includeStationLists: false)
        #expect(bgSnap.wirelessDeviceCount == 6)
        #expect(bgSnap.wifiStations.isEmpty)
        let capturedAfterBG = await transport.capturedRequests
        let bgRequests = Array(capturedAfterBG.dropFirst(captured.count))
        #expect(bgRequests.count == 1)
        #expect(bgRequests.first?.httpMethod == "GET")
        #expect(bgRequests.first?.url?.absoluteString.contains("loginfo") == true)
        #expect(bgRequests.first?.url?.absoluteString.contains("multi_data=1") == true)
        let stationQueriesAfterBG = capturedAfterBG.filter {
            $0.httpMethod == "GET" && ($0.url?.absoluteString.contains("cmd=station_list") ?? false)
        }
        #expect(stationQueriesAfterBG.count == 1)

        let postGoforms = captured.compactMap { req -> String? in
            guard req.httpMethod == "POST", let body = req.httpBody, let text = String(data: body, encoding: .utf8) else { return nil }
            return text.split(separator: "&").first(where: { $0.hasPrefix("goformId=") }).map(String.init)
        }
        #expect(postGoforms.contains("goformId=LOGOUT"))
        #expect(postGoforms.contains("goformId=DISCONNECT_NETWORK"))
        #expect(postGoforms.contains("goformId=CONNECT_NETWORK"))
    }

    @Test("Status poll re-logs in once after the session is kicked, without a separate loginfo query")
    func testStatusPollRecoversKickedSession() async throws {
        let transport = MockTransport()
        let config = try RouterEndpointConfig(baseURLString: "http://192.168.8.1")
        let client = ZTERouterClient(config: config, password: "fixture-password", transport: transport)

        _ = try await client.fetchStatus(includeStationLists: false)
        await transport.expireSession()
        let snap = try await client.fetchStatus(includeStationLists: false)
        #expect(snap.networkType == "SA")

        let captured = await transport.capturedRequests
        #expect(Self.loginPostCount(captured) == 2)
        #expect(!captured.contains { $0.url?.absoluteString.contains("cmd=loginfo") ?? false })
    }

    @Test("Firmware that omits loginfo from the merged status query falls back instead of logging in every poll")
    func testStatusPollFallsBackWhenLoginfoUnreliable() async throws {
        let transport = MockTransport(omitLoginfoInStatusQuery: true)
        let config = try RouterEndpointConfig(baseURLString: "http://192.168.8.1")
        let client = ZTERouterClient(config: config, password: "fixture-password", transport: transport)

        for _ in 0..<3 {
            let snap = try await client.fetchStatus(includeStationLists: false)
            #expect(snap.networkType == "SA")
        }
        let captured = await transport.capturedRequests
        #expect(Self.loginPostCount(captured) == 1)
        #expect(captured.contains { $0.url?.absoluteString.contains("cmd=loginfo") ?? false })
    }

    private static func loginPostCount(_ requests: [URLRequest]) -> Int {
        requests.filter { req in
            guard req.httpMethod == "POST", let body = req.httpBody, let text = String(data: body, encoding: .utf8) else { return false }
            return text.contains("goformId=LOGIN")
        }.count
    }

    @Test("Client surfaces wrongPassword error on code 3")
    func testWrongPasswordError() async throws {
        let transport = MockTransport(rejectLogin: true)
        let config = try RouterEndpointConfig(baseURLString: "http://192.168.8.1")
        let client = ZTERouterClient(config: config, password: "wrong", transport: transport)

        await #expect(throws: ZTERouterError.wrongPassword) {
            _ = try await client.fetchStatus()
        }
    }

    @Test("Watchdog config defaults, per-endpoint seconds, legacy migration, and weighted policy evaluation")
    func testWatchdogConfigAndPolicies() throws {
        let cfg = WatchdogConfig()
        #expect(cfg.autoStart == true)
        #expect(cfg.autoReconnectEnabled == false)
        #expect(cfg.triggerPolicy == .allUnreachable)
        #expect(cfg.failureWindowSec == 25)
        #expect(cfg.recheckIntervalSec == 2)
        #expect(cfg.postReconnectGraceSec == 60)
        #expect(cfg.maxConsecutiveReconnects == 3)
        #expect(cfg.cooldownSec == 300)
        #expect(cfg.endpoints.map(\.urlString) == ["http://cp.cloudflare.com/generate_204", "http://api.telegram.org/"])
        #expect(cfg.endpoints.map(\.intervalSec) == [5, 30])
        #expect(cfg.endpoints.allSatisfy { $0.isValidHTTPURL && $0.weight == 1 && $0.timeoutSec == 5 })

        // Backwards-compatible decoding of v1.0.4 JSON with global checkTimeoutMs / pollIntervalSec & proxy keys
        let v104JSON = Data("""
        {
          "autoStart": true,
          "checkTimeoutMs": 5000,
          "pollIntervalSec": 25,
          "recheckBeforeAct": 1,
          "recheckIntervalSec": 3,
          "maxConsecutiveReconnects": 3,
          "cooldownSec": 60,
          "triggerPolicy": "weighted",
          "onlyWhenWiFiMatched": false,
          "endpoints": [
            {"id":"00000000-0000-0000-0000-000000000001","isEnabled":true,"name":"661313 节点","urlString":"https://661313.xyz/test/success.txt","proxyMode":"system","weight":3,"expectedResponseText":"success"},
            {"id":"00000000-0000-0000-0000-000000000002","isEnabled":true,"name":"Custom","urlString":"https://custom.invalid/ping","proxyMode":"socks5","weight":1}
          ]
        }
        """.utf8)
        let decoded104 = try JSONDecoder().decode(WatchdogConfig.self, from: v104JSON)
        #expect(decoded104.endpoints[1].intervalSec == 25)
        #expect(decoded104.endpoints[1].timeoutSec == 5)
        let migrated104 = decoded104.migratingLegacyDefaults(fromVersion: 3)
        #expect(migrated104.endpoints[0].urlString == "https://661313.xyz/test/generate_204")
        #expect(migrated104.endpoints[0].intervalSec == 15)
        #expect(migrated104.endpoints[0].timeoutSec == 10)
        #expect(migrated104.endpoints[1].intervalSec == 25)
        #expect(migrated104.endpoints[1].timeoutSec == 5)
        #expect(migrated104.endpoints[0].weight == 1)
        #expect(migrated104.recheckIntervalSec == 2)
        #expect(migrated104.cooldownSec == 300)
        #expect(migrated104.failureWindowSec == 25)
        #expect(migrated104.postReconnectGraceSec == 60)
        #expect(migrated104.autoReconnectEnabled == false)

        // v1.0.5 (defaults version 4) config with user-tuned timeouts: only the hair-trigger defaults change.
        let v105JSON = Data("""
        {
          "autoStart": true,
          "recheckBeforeAct": 1,
          "recheckIntervalSec": 3,
          "maxConsecutiveReconnects": 3,
          "cooldownSec": 60,
          "triggerPolicy": "weighted",
          "onlyWhenWiFiMatched": false,
          "endpoints": [
            {"id":"00000000-0000-0000-0000-000000000001","isEnabled":true,"name":"661313 204","urlString":"https://661313.xyz/test/generate_204","weight":3,"intervalSec":15,"timeoutSec":10},
            {"id":"00000000-0000-0000-0000-000000000002","isEnabled":true,"name":"YouTube 204","urlString":"https://www.youtube.com/generate_204","weight":1,"intervalSec":33,"timeoutSec":10},
            {"id":"00000000-0000-0000-0000-000000000003","isEnabled":true,"name":"Custom","urlString":"https://custom.invalid/ping","weight":3,"intervalSec":20,"timeoutSec":10}
          ]
        }
        """.utf8)
        let migrated105 = try JSONDecoder().decode(WatchdogConfig.self, from: v105JSON).migratingLegacyDefaults(fromVersion: 4)
        #expect(migrated105.endpoints.map(\.weight) == [1, 1, 3])
        #expect(migrated105.endpoints.map(\.timeoutSec) == [10, 10, 10])
        #expect(migrated105.endpoints.map(\.intervalSec) == [15, 33, 20])
        #expect(migrated105.recheckIntervalSec == 2)
        #expect(migrated105.cooldownSec == 300)
        #expect(migrated105.failureWindowSec == 25)
        #expect(migrated105.postReconnectGraceSec == 60)
        #expect(migrated105.endpoints.count == 3)
        // Already-migrated configs keep whatever the user chose afterwards.
        var tuned = migrated105
        tuned.recheckIntervalSec = 3
        tuned.cooldownSec = 60
        #expect(tuned.migratingLegacyDefaults(fromVersion: 7) == tuned)
        #expect(tuned.migratingLegacyDefaults(fromVersion: 8) == tuned)

        // v1.1.0 (defaults version 5): untouched 30s/45s defaults and the 3-preset list move to the
        // new defaults; values the user tuned and custom endpoint lists stay as they are.
        let v110 = WatchdogConfig(
            failureWindowSec: 30,
            postReconnectGraceSec: 45,
            triggerPolicy: .weighted,
            endpoints: Array(WatchdogEndpoint.v8Presets.dropLast())
        ).migratingLegacyDefaults(fromVersion: 5)
        #expect(v110.failureWindowSec == 25)
        #expect(v110.postReconnectGraceSec == 60)
        #expect(v110.triggerPolicy == .allUnreachable)
        #expect(v110.endpoints.map(\.urlString) == WatchdogEndpoint.defaultPresets.map(\.urlString))
        let v110Tuned = WatchdogConfig(
            failureWindowSec: 40,
            postReconnectGraceSec: 90,
            endpoints: [WatchdogEndpoint(name: "Custom", urlString: "https://custom.invalid/ping")]
        )
        #expect(v110Tuned.migratingLegacyDefaults(fromVersion: 5) == v110Tuned)

        // defaults version 6: untouched 60s/300s move to the current defaults and 3s/4s preset timeouts to 10s
        // while preserving custom weights and without re-adding Telegram if removed on v6.
        let v6Config = WatchdogConfig(
            failureWindowSec: 60,
            postReconnectGraceSec: 300,
            endpoints: [
                WatchdogEndpoint(name: "661313 204", urlString: "https://661313.xyz/test/generate_204", weight: 2, intervalSec: 15, timeoutSec: 3),
                WatchdogEndpoint(name: "YouTube 204", urlString: "https://www.youtube.com/generate_204", weight: 1, intervalSec: 33, timeoutSec: 4),
                WatchdogEndpoint(name: "Cloudflare DoH", urlString: "https://cloudflare-dns.com/cdn-cgi/trace", weight: 1, intervalSec: 33, timeoutSec: 4)
            ]
        ).migratingLegacyDefaults(fromVersion: 6)
        #expect(v6Config.failureWindowSec == 25)
        #expect(v6Config.postReconnectGraceSec == 60)
        #expect(v6Config.endpoints.count == 3)
        #expect(v6Config.endpoints.map(\.weight) == [2, 1, 1])
        #expect(v6Config.endpoints.map(\.timeoutSec) == [10, 10, 10])

        // Legacy untouched preset sets migrate cleanly to v1.1.0 defaults
        for oldURLs in WatchdogEndpoint.legacyPresetURLSets {
            let legacy = WatchdogConfig(
                triggerPolicy: .allUnreachable,
                endpoints: oldURLs.map { WatchdogEndpoint(name: "Legacy", urlString: $0) }
            ).migratingLegacyDefaults(fromVersion: 0)
            #expect(legacy.triggerPolicy == .allUnreachable)
            #expect(legacy.endpoints.map(\.urlString) == WatchdogEndpoint.defaultPresets.map(\.urlString))
        }

        // Weighted evaluation: primary (3) dominates two secondaries (1 + 1)
        let primaryOK = EndpointProbeOutcome(id: UUID(), name: "661313", urlString: "https://example.invalid", weight: 3, reachable: true, statusCode: 204, elapsedMs: 30)
        let primaryFail = EndpointProbeOutcome(id: UUID(), name: "661313", urlString: "https://example.invalid", weight: 3, reachable: false, errorMessage: "timeout")
        let sec1OK = EndpointProbeOutcome(id: UUID(), name: "S1", urlString: "https://example.invalid", weight: 1, reachable: true, statusCode: 204, elapsedMs: 50)
        let sec1Fail = EndpointProbeOutcome(id: UUID(), name: "S1", urlString: "https://example.invalid", weight: 1, reachable: false, errorMessage: "timeout")
        let sec2OK = EndpointProbeOutcome(id: UUID(), name: "S2", urlString: "https://example.invalid", weight: 1, reachable: true, statusCode: 200, elapsedMs: 40)
        let sec2Fail = EndpointProbeOutcome(id: UUID(), name: "S2", urlString: "https://example.invalid", weight: 1, reachable: false, errorMessage: "timeout")

        #expect(WatchdogEvaluator.isHealthy(outcomes: [primaryOK, sec1Fail, sec2Fail], policy: .weighted) == true)
        #expect(WatchdogEvaluator.isHealthy(outcomes: [primaryFail, sec1OK, sec2OK], policy: .weighted) == false)
        #expect(WatchdogEvaluator.isHealthy(outcomes: [primaryFail, sec1OK, sec2OK], policy: .allUnreachable) == true)
        #expect(WatchdogEvaluator.isHealthy(outcomes: [primaryFail, sec1Fail, sec2Fail], policy: .allUnreachable) == false)
        #expect(WatchdogEvaluator.isHealthy(outcomes: [primaryOK, sec1Fail], policy: .anyUnreachable) == false)
        #expect(WatchdogEvaluator.isHealthy(outcomes: [primaryOK, sec1OK], policy: .anyUnreachable) == true)

        // Default 1/1/1 weights: one endpoint down is healthy, two down is not.
        let equalOK = EndpointProbeOutcome(id: UUID(), name: "E", urlString: "https://example.invalid", weight: 1, reachable: true, statusCode: 204)
        let equalFail = EndpointProbeOutcome(id: UUID(), name: "E", urlString: "https://example.invalid", weight: 1, reachable: false, errorMessage: "timeout")
        #expect(WatchdogEvaluator.isHealthy(outcomes: [equalFail, equalOK, equalOK], policy: .weighted) == true)
        #expect(WatchdogEvaluator.isHealthy(outcomes: [equalFail, equalFail, equalOK], policy: .weighted) == false)
    }

    @Test("Watchdog schedules per-endpoint independent intervals cleanly")
    func testPerEndpointScheduling() async {
        let fast = WatchdogEndpoint(name: "Fast", urlString: "https://fast.invalid", weight: 3, intervalSec: 15, timeoutSec: 3)
        let slow = WatchdogEndpoint(name: "Slow", urlString: "https://slow.invalid", weight: 1, intervalSec: 33, timeoutSec: 4)
        var cfg = WatchdogConfig(triggerPolicy: .weighted)
        cfg.endpoints = [fast, slow]

        let counter = EndpointCallCounter()
        let prober = CountingProber(counter: counter)
        let router = MockReconnectRouter()
        let runner = WatchdogRunner(sleep: { _ in try await Task.sleep(for: .milliseconds(5)) })

        let task = Task {
            await runner.run(config: cfg, prober: prober, router: router) { _ in }
        }

        // Wait until Fast reaches at least 4 probes (t=0, 15, 30, 45)
        for _ in 0..<100 {
            if await counter.count(for: fast.id) >= 4 { break }
            try? await Task.sleep(for: .milliseconds(10))
        }
        task.cancel()
        await task.value

        let fastCount = await counter.count(for: fast.id)
        let slowCount = await counter.count(for: slow.id)
        #expect(fastCount >= 4)
        #expect(slowCount >= 2 && slowCount < fastCount)
    }

    @Test("Watchdog ignores a blip: failing rounds that recover inside the window never reconnect")
    func testWatchdogBlipInsideWindowDoesNotReconnect() async {
        // Round 0 passes warm-up; round 1 fails, first recheck fails too (the old 2-fail trigger), second recheck recovers.
        let prober = ScriptedProber(roundResults: [true, false, false, true])
        let router = MockReconnectRouter()
        var cfg = Self.scenarioConfig(autoReconnect: false)
        cfg.endpoints = [WatchdogEndpoint(name: "Test", urlString: "https://example.invalid")]

        let collector = PhaseCollector()
        let task = Task {
            await WatchdogRunner(sleep: Self.fastSleep).run(config: cfg, prober: prober, router: router) { event in
                await collector.record(event)
            }
        }
        await Self.waitUntil { await prober.completedRounds >= 5 }
        task.cancel()
        await task.value

        #expect(await router.reconnectCount == 0)
        let phases = await collector.phases
        #expect(phases.contains(.confirming(elapsedSec: 0, windowSec: 15)))
        #expect(phases.contains(.confirming(elapsedSec: 5, windowSec: 15)))
        #expect(!phases.contains(.reconnecting))
        #expect(await collector.probeFailureCount == 1)
    }

    @Test("With auto reconnect off, a sustained failure notifies once and never redials")
    func testWatchdogAutoReconnectDisabledOnlyNotifies() async {
        // 1 failing round + failing rechecks fill the window, then the outage simply continues.
        let prober = ScriptedProber(roundResults: Array(repeating: false, count: 40))
        let router = MockReconnectRouter()
        var cfg = Self.scenarioConfig(autoReconnect: false)
        cfg.endpoints = [WatchdogEndpoint(name: "Test", urlString: "https://example.invalid")]

        let collector = PhaseCollector()
        let task = Task {
            await WatchdogRunner(sleep: Self.fastSleep).run(config: cfg, prober: prober, router: router) { event in
                await collector.record(event)
            }
        }
        await Self.waitUntil { await prober.completedRounds >= 20 }
        task.cancel()
        await task.value

        #expect(await router.reconnectCount == 0)
        #expect(await collector.autoTriggerCount == 0)
        #expect(await collector.probeFailureCount == 1)
        let phases = await collector.phases
        #expect(phases.contains(.paused(reason: "默认代理持续不通，自动重连未开启")))
        #expect(!phases.contains(.reconnecting))
    }

    @Test("Watchdog reconnects once after a full failure window, then verifies the link instead of a blind grace period")
    func testWatchdogSustainedFailureReconnectsOnceThenVerifies() async {
        // Round 0 ok (warm-up), 1 failing round + 3 failing rechecks (3 x 5s = 15s default window) -> reconnect
        // -> first verification round 3s later is healthy.
        let prober = ScriptedProber(roundResults: [true] + Array(repeating: false, count: 4))
        let router = MockReconnectRouter()
        var cfg = Self.scenarioConfig()
        cfg.endpoints = [WatchdogEndpoint(name: "Test", urlString: "https://example.invalid")]

        let collector = PhaseCollector()
        let sleeps = SleepRecorder()
        let runner = WatchdogRunner(sleep: { duration in
            await sleeps.record(duration)
            try await Task.sleep(for: .milliseconds(2))
        })
        let task = Task {
            await runner.run(config: cfg, prober: prober, router: router) { event in
                await collector.record(event)
            }
        }
        await Self.waitUntil { await prober.completedRounds >= 7 }
        task.cancel()
        await task.value

        #expect(await router.reconnectCount == 1)
        #expect(await collector.autoTriggerCount == 1)
        #expect(await collector.probeFailureCount == 1)
        #expect(await collector.autoFinishCount == 1)
        #expect(await collector.verifiedRecovered == [true])
        #expect(await collector.verifiedElapsed == [3])
        #expect(await collector.logMessages.contains("重连后验证通过（用时 3s）"))

        let phases = await collector.phases
        let beforeReconnect = phases.prefix { $0 != .reconnecting }
        #expect(beforeReconnect.filter(Self.isConfirming).count == 3)
        #expect(phases.contains(.verifying(elapsedSec: 0, windowSec: 60)))
        #expect(!phases.contains(where: Self.isCoolingDown))
        // Back to monitoring right after the healthy verification round.
        if let lastVerifying = phases.lastIndex(where: Self.isVerifying) {
            #expect(phases[(lastVerifying + 1)...].first == .monitoring)
        }

        // Verification probes after a 3s settle; nothing sleeps through a 60s/180s blind window any more.
        let recorded = await sleeps.durations
        #expect(!recorded.contains { $0 >= .seconds(60) })
        let settleIndex = recorded.firstIndex(of: .seconds(WatchdogRunner.settleSec))
        #expect(settleIndex.map { recorded[..<$0].filter { $0 == .seconds(5) }.count } == 3)
    }

    @Test("Verification that keeps failing redials directly, and the cooldown only follows the last failed verification")
    func testWatchdogFailedVerificationRedialsThenCoolsDown() async {
        // window 10s / recheck 5s = 2 rechecks; verification limit 20s = rounds at 3s, 8s, 13s, 18s, 23s.
        // Round 0 ok, rounds 1-3 confirm -> reconnect #1 -> rounds 4-8 verify (fail) -> reconnect #2 directly
        // -> rounds 9-13 verify (fail) -> cooldown -> round 14 healthy.
        let prober = ScriptedProber(roundResults: [true] + Array(repeating: false, count: 13))
        let router = MockReconnectRouter()
        var cfg = Self.scenarioConfig(window: 10, verifyLimit: 20, maxReconnects: 2, cooldown: 60)
        cfg.endpoints = [WatchdogEndpoint(name: "Test", urlString: "https://example.invalid")]

        let collector = PhaseCollector()
        let task = Task {
            await WatchdogRunner(sleep: Self.fastSleep).run(config: cfg, prober: prober, router: router) { event in
                await collector.record(event)
            }
        }
        await Self.waitUntil { await prober.completedRounds >= 16 }
        task.cancel()
        await task.value

        #expect(await router.reconnectCount == 2)
        #expect(await collector.autoTriggerCount == 2)
        #expect(await collector.triggerReasons == ["默认代理持续 10s 不通", "重连后 23s 仍不通"])
        #expect(await collector.verifiedRecovered == [false, false])
        #expect(await collector.verifiedElapsed == [23, 23])

        let phases = await collector.phases
        let reconnectIndices = phases.indices.filter { phases[$0] == .reconnecting }
        let cooldownIndex = phases.firstIndex(of: .coolingDown(seconds: 60))
        #expect(reconnectIndices.count == 2)
        #expect(cooldownIndex != nil)
        if reconnectIndices.count == 2, let cooldownIndex {
            let between = phases[reconnectIndices[0]..<reconnectIndices[1]]
            #expect(between.contains(.verifying(elapsedSec: 0, windowSec: 20)))
            #expect(between.contains(.verifying(elapsedSec: 18, windowSec: 20)))
            #expect(between.filter(Self.isConfirming).isEmpty)
            #expect(cooldownIndex > reconnectIndices[1])
            #expect(phases[reconnectIndices[1]..<cooldownIndex].contains(where: Self.isVerifying))
        }
        #expect(phases.filter(Self.isCoolingDown).count == 1)
    }

    @Test("A single allowed reconnect whose verification passes never cools down")
    func testWatchdogSingleReconnectVerifiedDoesNotCoolDown() async {
        // Round 0 ok, rounds 1-3 confirm (10s window) -> reconnect -> round 4 verification healthy.
        let prober = ScriptedProber(roundResults: [true, false, false, false])
        let router = MockReconnectRouter()
        var cfg = Self.scenarioConfig(window: 10, maxReconnects: 1, cooldown: 60)
        cfg.endpoints = [WatchdogEndpoint(name: "Test", urlString: "https://example.invalid")]

        let collector = PhaseCollector()
        let task = Task {
            await WatchdogRunner(sleep: Self.fastSleep).run(config: cfg, prober: prober, router: router) { event in
                await collector.record(event)
            }
        }
        await Self.waitUntil { await prober.completedRounds >= 6 }
        task.cancel()
        await task.value

        #expect(await router.reconnectCount == 1)
        #expect(await collector.verifiedRecovered == [true])
        let phases = await collector.phases
        #expect(phases.contains(where: Self.isVerifying))
        #expect(!phases.contains(where: Self.isCoolingDown))
    }

    @Test("Recovery on the second verification round counts even when the first round already used up the limit")
    func testWatchdogVerificationNeedsTwoRoundsBeforeRedial() async {
        // Every probe takes 20s (= endpoint timeout). Round 0 ok, round 1 fails, one recheck covers the 10s window
        // (5 + 20) -> reconnect. Verification round 1 ends at 3 + 20 = 23s, past the limit, but is only the first round,
        // so round 2 (48s) still runs and recovers: no second reconnect.
        let prober = ScriptedProber(roundResults: [true, false, false, false, true], elapsedMs: 20_000)
        let router = MockReconnectRouter()
        var cfg = Self.scenarioConfig(window: 10, verifyLimit: 20)
        cfg.endpoints = [WatchdogEndpoint(name: "Test", urlString: "https://example.invalid", timeoutSec: 20)]

        let collector = PhaseCollector()
        let task = Task {
            await WatchdogRunner(sleep: Self.fastSleep).run(config: cfg, prober: prober, router: router) { event in
                await collector.record(event)
            }
        }
        await Self.waitUntil { await prober.completedRounds >= 6 }
        task.cancel()
        await task.value

        #expect(await router.reconnectCount == 1)
        #expect(await collector.verifiedRecovered == [true])
        #expect(await collector.verifiedElapsed == [48])
        let phases = await collector.phases
        #expect(phases.contains(.verifying(elapsedSec: 23, windowSec: 20)))
        #expect(phases.filter { $0 == .reconnecting }.count == 1)
    }

    @Test("With one endpoint of the round reachable nothing is confirmed; a round that only probed a failing one is")
    func testWatchdogMixedRoundStaysInMonitoring() async {
        // t=30 (past the warm-up) probes both: fast answers, slow fails -> healthy. t=35 probes fast alone and it
        // fails -> confirmation, which the first full recheck ends.
        let fast = WatchdogEndpoint(name: "Fast", urlString: "http://fast.invalid", intervalSec: 5)
        let slow = WatchdogEndpoint(name: "Slow", urlString: "http://slow.invalid", intervalSec: 30)
        let prober = PerEndpointScriptedProber(scripts: [
            fast.id: Array(repeating: true, count: 7) + [false],
            slow.id: [true, false]
        ])
        let router = MockReconnectRouter()
        var cfg = Self.scenarioConfig(policy: .allUnreachable)
        cfg.endpoints = [fast, slow]

        let collector = PhaseCollector()
        let task = Task {
            await WatchdogRunner(sleep: Self.fastSleep).run(config: cfg, prober: prober, router: router) { event in
                await collector.record(event)
            }
        }
        await Self.waitUntil { await prober.callCount(for: fast.id) >= 10 }
        task.cancel()
        await task.value

        #expect(await router.reconnectCount == 0)
        #expect(await collector.probeFailureCount == 0)
        #expect(await collector.logMessages.contains { $0.hasPrefix("  不可达  Slow") })
        let trace = await collector.trace
        #expect(trace.filter { $0.hasPrefix("phase:异常确认中") }.count == 1)
        let confirmIndex = trace.firstIndex { $0.hasPrefix("phase:异常确认中") }
        #expect(confirmIndex.map { trace[..<$0].filter { $0 == "round" }.count } == 8)
        // The UI keeps showing endpoints that were not due in a round.
        #expect(await collector.roundOutcomeCounts.allSatisfy { $0 == 2 })
    }

    @Test("Losing the local network mid-round pauses judging even though another endpoint still answered")
    func testWatchdogMixedRoundWithLocalIssuePauses() async {
        let answered = WatchdogEndpoint(name: "Answered", urlString: "http://a.invalid", intervalSec: 5)
        let cutOff = WatchdogEndpoint(name: "CutOff", urlString: "http://b.invalid", intervalSec: 5)
        let prober = PerEndpointScriptedProber(scripts: [cutOff.id: [true, false]], localIssue: .networkDown)
        var cfg = Self.scenarioConfig(policy: .allUnreachable)
        cfg.endpoints = [answered, cutOff]

        let collector = PhaseCollector()
        let task = Task {
            await WatchdogRunner(sleep: Self.fastSleep).run(config: cfg, prober: prober, router: MockReconnectRouter()) { event in
                await collector.record(event)
            }
        }
        await Self.waitUntil { await prober.callCount(for: cutOff.id) >= 4 }
        task.cancel()
        await task.value

        #expect(await collector.logMessages.filter { $0.hasSuffix("暂停判定") }.count == 1)
        #expect(await collector.probeFailureCount == 0)
    }

    @Test("A failing endpoint that was the only one probed starts confirmation; a healthy first recheck is a blip with no notification")
    func testWatchdogSingleEndpointFailureStartsConfirmation() async {
        // Fast (15s) fails alone at t=15 while the others' last results are fine (weighted 2/3 still healthy),
        // and alone again in the first full recheck: weighted healthy -> blip, no notification, no redial.
        let fast = WatchdogEndpoint(name: "661313 204", urlString: "https://fast.invalid", intervalSec: 15)
        let slowA = WatchdogEndpoint(name: "A", urlString: "https://a.invalid", intervalSec: 33)
        let slowB = WatchdogEndpoint(name: "B", urlString: "https://b.invalid", intervalSec: 33)
        let prober = PerEndpointScriptedProber(scripts: [fast.id: [true, false, false]])
        let router = MockReconnectRouter()
        var cfg = Self.scenarioConfig(policy: .weighted)
        cfg.endpoints = [fast, slowA, slowB]

        let collector = PhaseCollector()
        let task = Task {
            await WatchdogRunner(sleep: Self.fastSleep).run(config: cfg, prober: prober, router: router) { event in
                await collector.record(event)
            }
        }
        await Self.waitUntil { await prober.callCount(for: fast.id) >= 4 }
        task.cancel()
        await task.value

        #expect(await router.reconnectCount == 0)
        #expect(await collector.probeFailureCount == 0)
        let phases = await collector.phases
        #expect(phases.contains(.confirming(elapsedSec: 0, windowSec: 15)))
        #expect(!phases.contains(.confirming(elapsedSec: 5, windowSec: 15)))
        #expect(await collector.logMessages.contains("确认期内恢复通畅，判定为瞬时抖动，不重连"))
    }

    @Test("Local network loss pauses judging without notifying or redialing, and judging resumes only after warm-up")
    func testWatchdogLocalNetworkDownPausesJudging() async {
        // 5s endpoint. Rounds 0-5 report "not connected to internet" (t=0..25); round 6 (t=30) is a plain failure,
        // which ends the pause and starts a 15s warm-up: rounds 7 (t=35) and 8 (t=40) are ignored, round 9
        // (t=45) starts confirmation, round 10 recovers.
        let prober = ScriptedProber(roundResults: Array(repeating: false, count: 10), localDownRounds: Set(0..<6))
        let router = MockReconnectRouter()
        var cfg = Self.scenarioConfig()
        cfg.endpoints = [WatchdogEndpoint(name: "Test", urlString: "https://example.invalid", intervalSec: 5)]

        let collector = PhaseCollector()
        let task = Task {
            await WatchdogRunner(sleep: Self.fastSleep).run(config: cfg, prober: prober, router: router) { event in
                await collector.record(event)
            }
        }
        await Self.waitUntil { await prober.completedRounds >= 12 }
        task.cancel()
        await task.value

        #expect(await router.reconnectCount == 0)
        #expect(await collector.autoTriggerCount == 0)
        #expect(await collector.probeFailureCount == 0)
        #expect(await collector.phases.contains(.paused(reason: "本机网络未连接，等待恢复")))
        let logs = await collector.logMessages
        #expect(logs.filter { $0 == "本机网络未连接，暂停判定" }.count == 1)

        let trace = await collector.trace
        let recoveredIndex = trace.firstIndex(of: "log:本机网络已恢复")
        let confirmIndex = trace.firstIndex { $0.hasPrefix("phase:异常确认中") }
        #expect(recoveredIndex != nil && confirmIndex != nil)
        if let recoveredIndex, let confirmIndex {
            #expect(recoveredIndex < confirmIndex)
            #expect(trace[recoveredIndex..<confirmIndex].filter { $0 == "round" }.count == 3)
        }

        // Losing the local network mid-verification abandons the verification: no verdict, no redial.
        let verifyProber = ScriptedProber(roundResults: [], localDownRounds: [0, 1])
        let verifyRouter = MockReconnectRouter()
        let verifyCollector = PhaseCollector()
        let verifyTask = Task {
            await WatchdogRunner(sleep: Self.fastSleep).run(
                config: cfg, prober: verifyProber, router: verifyRouter, startInVerification: true
            ) { event in
                await verifyCollector.record(event)
            }
        }
        await Self.waitUntil { await verifyProber.completedRounds >= 4 }
        verifyTask.cancel()
        await verifyTask.value

        #expect(await verifyRouter.reconnectCount == 0)
        #expect(await verifyCollector.verifiedRecovered.isEmpty)
        #expect(await verifyCollector.phases.contains(.paused(reason: "本机网络未连接，等待恢复")))
        #expect(await verifyCollector.logMessages.contains("本机网络已恢复"))
    }

    @Test("A failing reconnect API call counts toward the limit and backs off 15s, 30s, then cools down")
    func testWatchdogReconnectAPIFailureBacksOff() async {
        // Each outage: 1 failing round + 3 failing rechecks -> redial throws transportError.
        // #1 -> backoff 15s, #2 -> backoff 30s, #3 reaches the limit (3) -> cooldown; never verifies.
        let prober = ScriptedProber(roundResults: [true] + Array(repeating: false, count: 12))
        let router = MockReconnectRouter(errors: Array(repeating: .transportError("simulated timeout"), count: 3))
        var cfg = Self.scenarioConfig()
        cfg.endpoints = [WatchdogEndpoint(name: "Test", urlString: "https://example.invalid")]

        let collector = PhaseCollector()
        let sleeps = SleepRecorder()
        let runner = WatchdogRunner(sleep: { duration in
            await sleeps.record(duration)
            try await Task.sleep(for: .milliseconds(2))
        })
        let task = Task {
            await runner.run(config: cfg, prober: prober, router: router) { event in
                await collector.record(event)
            }
        }
        await Self.waitUntil { await prober.completedRounds >= 14 }
        task.cancel()
        await task.value

        #expect(await router.reconnectCount == 3)
        #expect(await collector.autoFailCount == 3)
        #expect(await collector.autoFinishCount == 0)
        #expect(await collector.verifiedRecovered.isEmpty)

        let phases = await collector.phases
        #expect(phases.contains(.paused(reason: "路由器暂时无法访问，15s 后重试")))
        #expect(phases.contains(.paused(reason: "路由器暂时无法访问，30s 后重试")))
        #expect(phases.contains(.coolingDown(seconds: 300)))
        #expect(!phases.contains(where: Self.isVerifying))

        let recorded = await sleeps.durations
        #expect(!recorded.contains(.seconds(WatchdogRunner.settleSec)))
        let backoff15 = recorded.firstIndex(of: .seconds(15))
        let backoff30 = recorded.firstIndex(of: .seconds(30))
        let cooldown = recorded.firstIndex(of: .seconds(300))
        #expect(backoff15 != nil && backoff30 != nil && cooldown != nil)
        if let backoff15, let backoff30, let cooldown {
            #expect(backoff15 < backoff30 && backoff30 < cooldown)
        }
    }

    @Test("Recovering after a failed reconnect call resets the backoff for the next outage")
    func testWatchdogBackoffRestartsAfterRecovery() async {
        // Two outages of 1 + 3 failing rounds, each ending in a redial that throws, with a healthy round after each.
        let outage = Array(repeating: false, count: 4)
        let prober = ScriptedProber(roundResults: [true] + outage + [true] + outage)
        let router = MockReconnectRouter(errors: Array(repeating: .transportError("simulated timeout"), count: 2))
        var cfg = Self.scenarioConfig()
        cfg.endpoints = [WatchdogEndpoint(name: "Test", urlString: "https://example.invalid")]

        let collector = PhaseCollector()
        let task = Task {
            await WatchdogRunner(sleep: Self.fastSleep).run(config: cfg, prober: prober, router: router) { event in
                await collector.record(event)
            }
        }
        await Self.waitUntil { await prober.completedRounds >= 11 }
        task.cancel()
        await task.value

        #expect(await router.reconnectCount == 2)
        let backoffs = await collector.trace.filter { $0.contains("路由器暂时无法访问") && $0.hasPrefix("phase:") }
        #expect(backoffs == Array(repeating: "phase:已暂停：路由器暂时无法访问，15s 后重试", count: 2))
    }

    @Test("Start-up warm-up: failures in the first 15s are only logged, the first one after it confirms")
    func testWatchdogStartupWarmup() async {
        // 5s endpoint: rounds at t=0, 5, 10 fail inside warm-up; round 3 (t=15) fails -> confirmation; round 4 recovers.
        let prober = ScriptedProber(roundResults: [false, false, false, false, true])
        let router = MockReconnectRouter()
        var cfg = Self.scenarioConfig()
        cfg.endpoints = [WatchdogEndpoint(name: "Test", urlString: "https://example.invalid", intervalSec: 5)]

        let collector = PhaseCollector()
        let task = Task {
            await WatchdogRunner(sleep: Self.fastSleep).run(config: cfg, prober: prober, router: router) { event in
                await collector.record(event)
            }
        }
        await Self.waitUntil { await prober.completedRounds >= 6 }
        task.cancel()
        await task.value

        #expect(await router.reconnectCount == 0)
        #expect(await collector.probeFailureCount == 0)
        #expect(await collector.logMessages.contains { $0.hasPrefix("暖机 15s") })
        let trace = await collector.trace
        let confirmIndex = trace.firstIndex { $0.hasPrefix("phase:异常确认中") }
        #expect(confirmIndex.map { trace[..<$0].filter { $0 == "round" }.count } == 4)
    }

    @Test("startInVerification begins with verification (no monitoring round) and treats the manual reconnect as attempt one")
    func testWatchdogStartInVerification() async {
        #expect(WatchdogPhase.verifying(elapsedSec: 15, windowSec: 60).displayLabel == "重连后验证中 (15/60s)")

        let prober = ScriptedProber(roundResults: [true])
        let router = MockReconnectRouter()
        var cfg = Self.scenarioConfig()
        cfg.endpoints = [WatchdogEndpoint(name: "Test", urlString: "https://example.invalid")]

        let collector = PhaseCollector()
        let sleeps = SleepRecorder()
        let runner = WatchdogRunner(sleep: { duration in
            await sleeps.record(duration)
            try await Task.sleep(for: .milliseconds(2))
        })
        let task = Task {
            await runner.run(config: cfg, prober: prober, router: router, startInVerification: true) { event in
                await collector.record(event)
            }
        }
        await Self.waitUntil { await prober.completedRounds >= 2 }
        task.cancel()
        await task.value

        #expect(await collector.phases.first == .verifying(elapsedSec: 0, windowSec: 60))
        #expect(await sleeps.durations.first == .seconds(WatchdogRunner.settleSec))
        #expect(await collector.verifiedRecovered == [true])
        #expect(await router.reconnectCount == 0)
        #expect(await collector.logMessages.contains("以重连后验证模式启动（手动重连接管）"))

        // With a limit of 1, a failed verification of the manual reconnect goes straight to cooldown.
        let failingProber = ScriptedProber(roundResults: Array(repeating: false, count: 5))
        let failingRouter = MockReconnectRouter()
        var oneShot = cfg
        oneShot.postReconnectGraceSec = 20
        oneShot.maxConsecutiveReconnects = 1
        oneShot.cooldownSec = 60
        let failingCollector = PhaseCollector()
        let failingTask = Task {
            await WatchdogRunner(sleep: Self.fastSleep).run(
                config: oneShot, prober: failingProber, router: failingRouter, startInVerification: true
            ) { event in
                await failingCollector.record(event)
            }
        }
        await Self.waitUntil { await failingProber.completedRounds >= 6 }
        failingTask.cancel()
        await failingTask.value

        #expect(await failingRouter.reconnectCount == 0)
        #expect(await failingCollector.verifiedRecovered == [false])
        #expect(await failingCollector.phases.contains(.coolingDown(seconds: 60)))

        // With auto reconnect off, a failed verification of a manual reconnect never redials on its own.
        let manualOnlyProber = ScriptedProber(roundResults: Array(repeating: false, count: 8))
        let manualOnlyRouter = MockReconnectRouter()
        var manualOnly = cfg
        manualOnly.autoReconnectEnabled = false
        manualOnly.postReconnectGraceSec = 20
        let manualOnlyCollector = PhaseCollector()
        let manualOnlyTask = Task {
            await WatchdogRunner(sleep: Self.fastSleep).run(
                config: manualOnly, prober: manualOnlyProber, router: manualOnlyRouter, startInVerification: true
            ) { event in
                await manualOnlyCollector.record(event)
            }
        }
        await Self.waitUntil { await manualOnlyProber.completedRounds >= 7 }
        manualOnlyTask.cancel()
        await manualOnlyTask.value

        #expect(await manualOnlyRouter.reconnectCount == 0)
        #expect(await manualOnlyCollector.verifiedRecovered == [false])
        #expect(await manualOnlyCollector.logMessages.contains("自动重连未开启，不再重拨，继续监测"))
        #expect(!(await manualOnlyCollector.phases.contains(.reconnecting)))
    }

    @Test("Defaults v8 migration: only the untouched 180s grace becomes the verification limit default")
    func testWatchdogV8Migration() {
        #expect(WatchdogConfig.defaultPostReconnectGraceSec == 60)
        #expect(WatchdogConfig.postReconnectGraceRange == 20...600)

        // v7: the untouched 180s default moves to the current default.
        #expect(WatchdogConfig(postReconnectGraceSec: 180).migratingLegacyDefaults(fromVersion: 7).postReconnectGraceSec == 60)

        // v7 values the user chose stay exactly as they are (the pre-v7 45/300, 30/60, 3/4 rules no longer run).
        let tunedPresets = WatchdogEndpoint.v8Presets.dropLast().enumerated().map { idx, preset in
            var copy = preset
            copy.timeoutSec = idx.isMultiple(of: 2) ? 3 : 4
            return copy
        }
        let v7Tuned45 = WatchdogConfig(failureWindowSec: 30, postReconnectGraceSec: 45, endpoints: tunedPresets)
        #expect(v7Tuned45.migratingLegacyDefaults(fromVersion: 7) == v7Tuned45)
        let v7Tuned300 = WatchdogConfig(failureWindowSec: 60, postReconnectGraceSec: 300, endpoints: tunedPresets)
        #expect(v7Tuned300.migratingLegacyDefaults(fromVersion: 7) == v7Tuned300)

        // v6 legacy defaults still end on the current defaults; a custom value survives.
        let v6Defaults = WatchdogConfig(failureWindowSec: 60, postReconnectGraceSec: 300, endpoints: tunedPresets)
            .migratingLegacyDefaults(fromVersion: 6)
        #expect(v6Defaults.failureWindowSec == 25)
        #expect(v6Defaults.postReconnectGraceSec == 60)
        #expect(v6Defaults.endpoints.allSatisfy { $0.timeoutSec == 10 })
        #expect(WatchdogConfig(postReconnectGraceSec: 45).migratingLegacyDefaults(fromVersion: 6).postReconnectGraceSec == 60)
        #expect(WatchdogConfig(postReconnectGraceSec: 90).migratingLegacyDefaults(fromVersion: 6).postReconnectGraceSec == 90)

        // A 180s limit chosen on v8 survives; out-of-range values are clamped.
        let v8 = WatchdogConfig(postReconnectGraceSec: 180)
        #expect(v8.migratingLegacyDefaults(fromVersion: 8) == v8)
        #expect(WatchdogConfig(postReconnectGraceSec: 5).migratingLegacyDefaults(fromVersion: 8).postReconnectGraceSec == 20)
    }

    @Test("Defaults v9 migration: the old preset list becomes the 默认代理 probes, edited lists and tuned values stay")
    func testWatchdogV9Migration() {
        var reweighted = WatchdogEndpoint.v8Presets
        reweighted[0].weight = 2
        let untouched = WatchdogConfig(
            autoReconnectEnabled: true, failureWindowSec: 15, recheckIntervalSec: 5, postReconnectGraceSec: 60,
            triggerPolicy: .weighted, endpoints: reweighted
        ).migratingLegacyDefaults(fromVersion: 8)
        #expect(untouched.endpoints.map(\.urlString) == WatchdogEndpoint.defaultPresets.map(\.urlString))
        #expect(untouched.triggerPolicy == .allUnreachable)
        #expect(untouched.autoReconnectEnabled)
        #expect(untouched.failureWindowSec == 25)
        #expect(untouched.recheckIntervalSec == 2)
        #expect(untouched.postReconnectGraceSec == 60)

        let edited = WatchdogConfig(
            failureWindowSec: 40, recheckIntervalSec: 7, postReconnectGraceSec: 90, triggerPolicy: .weighted,
            endpoints: [WatchdogEndpoint(name: "Custom", urlString: "https://custom.invalid/ping")]
        )
        #expect(edited.migratingLegacyDefaults(fromVersion: 8) == edited)
        let current = WatchdogConfig(failureWindowSec: 15, recheckIntervalSec: 5, postReconnectGraceSec: 60)
        #expect(current.migratingLegacyDefaults(fromVersion: 9) == current)
    }

    @Test("Defaults v10 migration: only the untouched v9 timings slow down, tuned values and custom endpoints stay")
    func testWatchdogV10Migration() {
        func v9Endpoints(presetTimeoutSec: Int) -> [WatchdogEndpoint] {
            WatchdogEndpoint.defaultPresets.map {
                var copy = $0
                copy.timeoutSec = presetTimeoutSec
                return copy
            } + [WatchdogEndpoint(name: "Custom", urlString: "https://custom.invalid/ping", timeoutSec: 3)]
        }
        let untouched = WatchdogConfig(
            autoReconnectEnabled: true, failureWindowSec: 10, postReconnectGraceSec: 20, endpoints: v9Endpoints(presetTimeoutSec: 3)
        ).migratingLegacyDefaults(fromVersion: 9)
        #expect(untouched.failureWindowSec == 25)
        #expect(untouched.postReconnectGraceSec == 60)
        #expect(untouched.endpoints.map(\.timeoutSec) == [5, 5, 3])
        #expect(untouched.autoReconnectEnabled)

        let tuned = WatchdogConfig(failureWindowSec: 40, postReconnectGraceSec: 90, endpoints: v9Endpoints(presetTimeoutSec: 8))
        #expect(tuned.migratingLegacyDefaults(fromVersion: 9) == tuned)
        // The same numbers chosen on another version are the user's own.
        let chosen = WatchdogConfig(failureWindowSec: 10, postReconnectGraceSec: 20, endpoints: v9Endpoints(presetTimeoutSec: 3))
        #expect(chosen.migratingLegacyDefaults(fromVersion: 10) == chosen)
    }

    @Test("Shipped defaults: a dead 默认代理 redials after five failing rounds and again about 60s after a redial that did not help")
    func testWatchdogDefaultTimingWithTimeouts() async {
        // Every failing probe times out at 5s. Rounds 1-5 confirm (4 x (2 + 5) = 28s) -> reconnect #1
        // -> rounds 6-14 verify (3+5, then +7 each: 8, 15, ... 64s) -> reconnect #2 -> round 15 recovers.
        let prober = ScriptedProber(roundResults: [true] + Array(repeating: false, count: 14), elapsedMs: 5_000)
        let router = MockReconnectRouter()
        var cfg = WatchdogConfig(autoReconnectEnabled: true)
        cfg.endpoints = [WatchdogEndpoint(name: "Test", urlString: "http://example.invalid")]

        let collector = PhaseCollector()
        let task = Task {
            await WatchdogRunner(sleep: Self.fastSleep).run(config: cfg, prober: prober, router: router) { event in
                await collector.record(event)
            }
        }
        await Self.waitUntil { await prober.completedRounds >= 17 }
        task.cancel()
        await task.value

        #expect(await router.reconnectCount == 2)
        #expect(await collector.triggerReasons == ["默认代理持续 28s 不通", "重连后 64s 仍不通"])
        #expect(await collector.verifiedRecovered == [false, true])
    }

    @Test("Bettbox not running pauses judging without redialing; healthy rounds are logged once a minute")
    func testWatchdogBettboxNotRunningAndHealthyLogThrottle() async {
        let prober = ScriptedProber(roundResults: Array(repeating: true, count: 40), localDownRounds: Set(1..<5), localIssue: .proxyNotRunning)
        let router = MockReconnectRouter()
        var cfg = WatchdogConfig(autoReconnectEnabled: true)
        cfg.endpoints = [WatchdogEndpoint(name: "Test", urlString: "http://example.invalid", intervalSec: 5)]

        let collector = PhaseCollector()
        let task = Task {
            await WatchdogRunner(sleep: Self.fastSleep).run(config: cfg, prober: prober, router: router) { event in
                await collector.record(event)
            }
        }
        await Self.waitUntil { await prober.completedRounds >= 24 }
        task.cancel()
        await task.value

        #expect(await router.reconnectCount == 0)
        #expect(await collector.probeFailureCount == 0)
        let logs = await collector.logMessages
        #expect(logs.filter { $0 == "Bettbox 未运行（127.0.0.1:7890 无法连接），暂停判定" }.count == 1)
        #expect(logs.contains("Bettbox 已恢复"))
        // 24+ rounds: round 0, the failing round 1, the recovery round 5, then one healthy round per 60s (12 x 5s).
        let verdicts = logs.filter { $0.hasPrefix("==> 本轮判定") }.count
        #expect(verdicts >= 5 && verdicts <= 7)
    }

    @Test("Slow failing probes count toward the failure window")
    func testWatchdogWindowCountsProbeDuration() async {
        // Each failing recheck takes 10s on top of the 5s pause: 4 rechecks cover the 60s window.
        let prober = ScriptedProber(roundResults: [true] + Array(repeating: false, count: 5), elapsedMs: 10_000)
        let router = MockReconnectRouter()
        var cfg = Self.scenarioConfig(window: 60)
        cfg.endpoints = [WatchdogEndpoint(name: "Test", urlString: "https://example.invalid", timeoutSec: 10)]

        let collector = PhaseCollector()
        let task = Task {
            await WatchdogRunner(sleep: Self.fastSleep).run(config: cfg, prober: prober, router: router) { event in
                await collector.record(event)
            }
        }
        await Self.waitUntil { await prober.completedRounds >= 7 }
        task.cancel()
        await task.value

        #expect(await router.reconnectCount == 1)
        let phases = await collector.phases
        #expect(phases.prefix { $0 != .reconnecting }.filter(Self.isConfirming) == [
            .confirming(elapsedSec: 0, windowSec: 60),
            .confirming(elapsedSec: 15, windowSec: 60),
            .confirming(elapsedSec: 30, windowSec: 60),
            .confirming(elapsedSec: 45, windowSec: 60)
        ])
    }

    /// Timing the runner scenarios below are written for, independent of the shipped defaults.
    private static func scenarioConfig(
        autoReconnect: Bool = true, window: Int = 15, verifyLimit: Int = 60, maxReconnects: Int = 3, cooldown: Int = 300,
        policy: WatchdogTriggerPolicy = .weighted
    ) -> WatchdogConfig {
        WatchdogConfig(
            autoReconnectEnabled: autoReconnect, failureWindowSec: window, recheckIntervalSec: 5,
            postReconnectGraceSec: verifyLimit, maxConsecutiveReconnects: maxReconnects, cooldownSec: cooldown, triggerPolicy: policy
        )
    }

    private static let fastSleep: @Sendable (Duration) async throws -> Void = { _ in
        try await Task.sleep(for: .milliseconds(2))
    }

    private static func isConfirming(_ phase: WatchdogPhase) -> Bool {
        if case .confirming = phase { return true }
        return false
    }

    private static func isVerifying(_ phase: WatchdogPhase) -> Bool {
        if case .verifying = phase { return true }
        return false
    }

    private static func isCoolingDown(_ phase: WatchdogPhase) -> Bool {
        if case .coolingDown = phase { return true }
        return false
    }

    private static func waitUntil(_ condition: @Sendable () async -> Bool) async {
        for _ in 0..<400 {
            if await condition() { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    @Test("Signal rating assessment and WAN IP change notification formatting")
    func testSignalRatingAndWANIPFormatting() throws {
        // Strong 5G SA signal -> excellent
        let strong = SignalEvaluator.evaluate(rsrp: -78, sinr: 24, rsrq: -8)
        #expect(strong.grade == .excellent)
        #expect(strong.score >= 85)

        // Poor signal -> poor/veryPoor even with decent SINR
        let weak = SignalEvaluator.evaluate(rsrp: -115, sinr: 12, rsrq: -16)
        #expect(weak.score <= 45)
        #expect(weak.grade == .poor || weak.grade == .veryPoor)

        // Parse 5G SA JSON with WAN IP and extract sample
        let json1 = Data("""
        {"ppp_status":"ipv4_ipv6_connected","network_type":"SA","nr5g_action_band":"n41","5g_rx0_rsrp":"-84","Z5g_SINR":"21.0","Z5g_rsrq":"-9","wan_ipaddr":"10.10.0.1","ipv6_wan_ipaddr":"2001:db8::1"}
        """.utf8)
        let snap1 = try RouterStatusParser.parse(jsonDataList: [json1])
        let sample = try #require(SignalEvaluator.sample(from: snap1))
        #expect(sample.rsrp == -84)
        #expect(sample.sinr == 21.0)

        let mu5120SampleJSON = Data("""
        {"ppp_status":"ipv4_ipv6_connected","network_type":"SA","nr5g_action_band":"n41","5g_rx0_rsrp":"-69","Z5g_SINR":"23.5","Z5g_rsrq":"-12"}
        """.utf8)
        let strongSnap = try RouterStatusParser.parse(jsonDataList: [mu5120SampleJSON])
        #expect(SignalEvaluator.menuBarSignalText(for: strongSnap) == "-69dBm 极佳")

        let disconnectedJSON = Data("""
        {"ppp_status":"ppp_disconnected","network_type":"SA","5g_rx0_rsrp":"-69"}
        """.utf8)
        let offlineSnap = try RouterStatusParser.parse(jsonDataList: [disconnectedJSON])
        #expect(SignalEvaluator.menuBarSignalText(for: offlineSnap) == "断网")

        let beforeIP = WANIPSnapshot(snapshot: snap1)
        let afterIP = WANIPSnapshot(ipv4: "10.10.0.2", ipv6: "2001:db8::2")
        let autoMsg = WANIPChangeFormatter.formatNotificationMessage(
            isAutomatic: true,
            profileName: "CPE",
            state: .connected(rawStatus: "ipv4_ipv6_connected"),
            before: beforeIP,
            after: afterIP
        )
        #expect(autoMsg.title.contains("自动重连完成"))
        #expect(autoMsg.title.contains("IP 已变更"))
        #expect(autoMsg.body.contains("10.10.0.1 → 10.10.0.2"))
        #expect(autoMsg.body.contains("2001:db8::1 → 2001:db8::2"))

        let manualUnchanged = WANIPChangeFormatter.formatNotificationMessage(
            isAutomatic: false,
            profileName: "CPE",
            state: .connected(rawStatus: "ipv4_ipv6_connected"),
            before: beforeIP,
            after: beforeIP
        )
        #expect(manualUnchanged.title.contains("手动重连完成"))
        #expect(manualUnchanged.title.contains("未变化"))
        #expect(manualUnchanged.body.contains("10.10.0.1（未变化）"))
    }

    @Test("Log files round-trip entries, and daily files older than the retention window are deleted")
    func testLogFileStoreRetention() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("zte-log-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let now = Date()
        let day: TimeInterval = 86_400

        let rolling = LogFileStore(directory: dir, name: "watchdog", retentionDays: 3)
        rolling.append(WatchdogLogEntry(timestamp: now.addingTimeInterval(-5 * day), level: .info, message: "old"))
        rolling.append(WatchdogLogEntry(timestamp: now.addingTimeInterval(-2 * day), level: .warning, message: "kept\nline"))
        rolling.append(WatchdogLogEntry(timestamp: now, level: .error, message: "new\twith tab"))
        let kept = rolling.recentEntries(limit: 10)
        #expect(kept.map(\.message) == ["kept line", "new\twith tab"])
        #expect(kept.map(\.level) == [.warning, .error])
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).count == 2)
        #expect(rolling.recentEntries(limit: 1).map(\.message) == ["new\twith tab"])

        let single = LogFileStore(directory: dir, name: "reconnect")
        single.append(WatchdogLogEntry(timestamp: now.addingTimeInterval(-30 * day), message: "ancient"))
        single.append(WatchdogLogEntry(timestamp: now, message: "recent"))
        #expect(single.recentEntries(limit: 10).map(\.message) == ["ancient", "recent"])
        #expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent("reconnect.log").path))
    }

    @Test("URLEndpointProber rejects invalid URL and interprets HTTP gateway failure codes")
    func testProberValidation() async {
        let prober = URLEndpointProber()
        let badURL = WatchdogEndpoint(name: "Bad", urlString: "not-a-url")
        let out1 = await prober.check(badURL)
        #expect(out1.reachable == false)
        #expect(out1.errorMessage?.isEmpty == false)

        #expect(URLEndpointProber.failureMessage(forStatusCode: 200) == nil)
        #expect(URLEndpointProber.failureMessage(forStatusCode: 204) == nil)
        #expect(URLEndpointProber.failureMessage(forStatusCode: 301) == nil)
        #expect(URLEndpointProber.failureMessage(forStatusCode: 407) != nil)
        #expect(URLEndpointProber.failureMessage(forStatusCode: 502) != nil)
        #expect(URLEndpointProber.failureMessage(forStatusCode: 503) != nil)
        #expect(URLEndpointProber.failureMessage(forStatusCode: 504) != nil)

        // Only "this Mac is offline" marks a probe as local-network-down; timeouts and DNS stay WAN failures.
        #expect(out1.localIssue == nil)
        #expect(URLEndpointProber.isLocalNetworkDownError(URLError(.notConnectedToInternet)) == true)
        #expect(URLEndpointProber.isLocalNetworkDownError(NSError(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet)) == true)
        #expect(URLEndpointProber.isLocalNetworkDownError(URLError(.timedOut)) == false)
        #expect(URLEndpointProber.isLocalNetworkDownError(URLError(.cannotFindHost)) == false)
        #expect(URLEndpointProber.isLocalNetworkDownError(CancellationError()) == false)
    }

    @Test("A refused Bettbox port is a local issue, and so is any failure while this Mac has no network")
    func testProberLocalIssues() async throws {
        let endpoint = WatchdogEndpoint(name: "Test", urlString: "http://example.invalid/", timeoutSec: 3)

        // Port 1 on loopback has no listener, so the connection is refused immediately.
        let refused = await URLEndpointProber(proxyPort: 1, hasLocalNetwork: { true }).check(endpoint)
        #expect(refused.reachable == false)
        #expect(refused.localIssue == .proxyNotRunning)
        let offline = await URLEndpointProber(proxyPort: 1, hasLocalNetwork: { false }).check(endpoint)
        #expect(offline.localIssue == .networkDown)

        // A listening proxy that answers 502 / 204 decides reachability on its own.
        let dead = try StubProxy(status: "502 Bad Gateway")
        let deadOutcome = await URLEndpointProber(proxyPort: dead.port, hasLocalNetwork: { true }).check(endpoint)
        #expect(deadOutcome.reachable == false)
        #expect(deadOutcome.localIssue == nil)
        let alive = try StubProxy(status: "204 No Content")
        #expect(await URLEndpointProber(proxyPort: alive.port, hasLocalNetwork: { true }).check(endpoint).reachable)
    }

    @Test("Every probe is a plain HEAD on a connection of its own, even for hosts the system would upgrade to HTTPS", arguments: [
        ("http://api.telegram.org/", "http://api.telegram.org/"),
        ("http://user:secret@example.invalid/generate_204?a=1#private", "http://example.invalid/generate_204?a=1")
    ])
    func testProberUsesFreshConnections(urlString: String, requestTarget: String) async throws {
        let proxy = try StubProxy(status: "204 No Content")
        let prober = URLEndpointProber(proxyPort: proxy.port, hasLocalNetwork: { true })
        let endpoint = WatchdogEndpoint(name: "Test", urlString: urlString, timeoutSec: 2)

        for _ in 0..<2 {
            let outcome = await prober.check(endpoint)
            #expect(outcome.reachable)
            #expect(outcome.statusCode == 204)
        }
        #expect(proxy.requestLines == [["HEAD \(requestTarget) HTTP/1.1"], ["HEAD \(requestTarget) HTTP/1.1"]])
    }

    @Test("A proxy that never answers ends in a timeout, and cancelling a probe returns at once")
    func testProberTimeoutAndCancellation() async throws {
        let proxy = try StubProxy(status: nil)
        let prober = URLEndpointProber(proxyPort: proxy.port, hasLocalNetwork: { true })

        let timedOut = await prober.check(WatchdogEndpoint(name: "Test", urlString: "http://example.invalid/", timeoutSec: 1))
        #expect(timedOut.reachable == false)
        #expect(timedOut.errorMessage == "请求超时 (1s)")
        #expect(timedOut.localIssue == nil)

        let slow = WatchdogEndpoint(name: "Test", urlString: "http://example.invalid/", timeoutSec: 30)
        let start = ContinuousClock.now
        let task = Task { await prober.check(slow) }
        await Self.waitUntil { proxy.requestLines.count == 2 && !proxy.requestLines[1].isEmpty }
        task.cancel()
        #expect(await task.value.reachable == false)
        #expect(start.duration(to: .now) < .seconds(10))
    }

    @Test("Security tool keychain: exit codes map back to OSStatus, passwords survive the round trip encoding")
    func testSecurityToolKeychain() {
        let keychain = SecurityToolKeychain(service: "com.zte.routerbar.tests")
        for status in [
            KeychainLoadResult.errSecItemNotFoundCode, KeychainLoadResult.errSecInteractionNotAllowedCode,
            KeychainLoadResult.errSecInteractionRequiredCode, KeychainLoadResult.errSecUserCanceledCode,
            KeychainLoadResult.errSecAuthFailedCode, KeychainLoadResult.cssmErrCSPInDarkWake
        ] {
            // A process exit code keeps only the low byte.
            #expect(SecurityToolKeychain.status(fromExitCode: Int32(UInt8(truncatingIfNeeded: status))) == status)
        }
        #expect(SecurityToolKeychain.status(fromExitCode: 0) == 0)
        #expect(SecurityToolKeychain.status(fromExitCode: 45) == 45)

        for password in ["admin", "a \"b\" \\ $c", "pä ss 密码"] {
            let words = keychain.saveCommand(password, account: "A").split(separator: " ").map(String.init)
            #expect(words.count == 8 && words.last == "-U\n")
            #expect(SecurityToolKeychain.decode(words[6] + "\n") == password)
        }
        #expect(keychain.load(account: UUID().uuidString) == .notFound)
    }

    @Test("Keychain OSStatus classification distinguishes DarkWake deferral from user denial and missing item")
    func testKeychainLoadResultClassification() {
        #expect(KeychainLoadResult.classify(status: 0, password: "pw") == .found("pw"))
        #expect(KeychainLoadResult.classify(status: 0, password: "") == .notFound)
        #expect(KeychainLoadResult.classify(status: 0, password: nil) == .notFound)
        #expect(KeychainLoadResult.classify(status: -25_300, password: nil) == .notFound)

        #expect(KeychainLoadResult.classify(status: -2_147_415_834, password: nil) == .deferredBySystem(-2_147_415_834))
        #expect(KeychainLoadResult.classify(status: -25_308, password: nil) == .deferredBySystem(-25_308))
        #expect(KeychainLoadResult.classify(status: -25_315, password: nil) == .deferredBySystem(-25_315))

        #expect(KeychainLoadResult.classify(status: -128, password: nil) == .deniedOrFailed(-128))
        #expect(KeychainLoadResult.classify(status: -25_293, password: nil) == .deniedOrFailed(-25_293))
        #expect(KeychainLoadResult.classify(status: -50, password: nil) == .deniedOrFailed(-50))
    }

    @Test("Denied Keychain item keeps hasStoredPassword=true and never auto-retries until explicit user retry")
    func testKeychainDeniedStateNeverAutoRetries() {
        let p1 = UUID()
        let p2 = UUID()
        var callCounts: [UUID: Int] = [:]
        var allowP1 = false
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)

        var sm = ProfileCredentialStateMachine()
        let (firstEval, firstDiag) = sm.loadActiveProfile(id: p1, isInteractiveGUI: true, now: t0) { id in
            callCounts[id, default: 0] += 1
            return allowP1 ? .found("unlocked-pw") : .deniedOrFailed(-128)
        }
        #expect(firstEval.hasStoredPassword == true)
        #expect(firstEval.isCredentialReady == false)
        #expect(firstEval.issue == .deniedOrFailed(status: -128))
        #expect(firstDiag?.contains("-128") == true)
        #expect(callCounts[p1] == 1)

        // Even 60s later in active GUI, neither loadActiveProfile nor preloadAllProfilesIfNeeded retries p1.
        allowP1 = true
        let (secondEval, _) = sm.loadActiveProfile(id: p1, isInteractiveGUI: true, now: t0.addingTimeInterval(60)) { id in
            callCounts[id, default: 0] += 1
            return .found("unlocked-pw")
        }
        #expect(secondEval.isCredentialReady == false)
        #expect(callCounts[p1] == 1)

        _ = sm.preloadAllProfilesIfNeeded(profileIDs: [p1, p2], isInteractiveGUI: true, now: t0.addingTimeInterval(65)) { id in
            callCounts[id, default: 0] += 1
            return id == p1 ? .found("unlocked-pw") : .found("pw-2")
        }
        #expect(callCounts[p1] == 1)
        #expect(callCounts[p2] == 1)

        // Explicit user retry unlocks p1 immediately.
        let (explicitEval, _) = sm.loadActiveProfile(
            id: p1,
            isInteractiveGUI: true,
            userInitiatedRetry: true,
            now: t0.addingTimeInterval(66)
        ) { id in
            callCounts[id, default: 0] += 1
            return .found("unlocked-pw")
        }
        #expect(explicitEval.isCredentialReady == true)
        #expect(explicitEval.password == "unlocked-pw")
        #expect(explicitEval.issue == nil)
        #expect(callCounts[p1] == 2)
    }

    @Test("DarkWake init deferral skips non-GUI retries, respects 3s cooldown, and preloads all profiles on GUI wake")
    func testDarkWakeInitDeferralAndGUIPreload() {
        let pDefault = UUID()
        let pPocket = UUID()
        var calls: [UUID: Int] = [:]
        let t0 = Date(timeIntervalSince1970: 1_700_001_000)

        var sm = ProfileCredentialStateMachine(initialSSID: "Home_CPE")
        // Cold start in DarkWake (`wifiOnlyLaunch`): active profile returns CSSMERR_CSP_IN_DARK_WAKE.
        let (darkEval, diag) = sm.loadActiveProfile(id: pDefault, isInteractiveGUI: false, now: t0) { id in
            calls[id, default: 0] += 1
            return .deferredBySystem(-2_147_415_834)
        }
        sm.noteWatchdogPausedForDeferredCredential(wasRunning: false, autoStart: true, userStoppedWatchdog: false)

        #expect(darkEval.hasStoredPassword == true)
        #expect(darkEval.isCredentialReady == false)
        #expect(darkEval.issue == .deferredBySystem(status: -2_147_415_834))
        #expect(diag?.contains("-2147415834") == true)
        #expect(sm.watchdogPausedBySystem == true)
        #expect(sm.hasPreloadedAllProfilesInGUI == false)
        #expect(calls[pDefault] == 1)
        #expect(calls[pPocket, default: 0] == 0)

        // Non-GUI event 10s later does not touch Keychain and does not schedule a GUI cooldown timer.
        _ = sm.loadActiveProfile(id: pDefault, isInteractiveGUI: false, now: t0.addingTimeInterval(10)) { id in
            calls[id, default: 0] += 1
            return .found("should-not-run")
        }
        #expect(calls[pDefault] == 1)
        #expect(sm.nextCooldownRetryDelaySec(now: t0.addingTimeInterval(1.0)) == nil)

        // GUI wake at t0 + 1s: preloads pPocket, while pDefault is still inside the 3s per-profile retry cooldown
        // and exposes the exact remaining cooldown delay (~2.0s) for a one-shot follow-up retry.
        _ = sm.preloadAllProfilesIfNeeded(profileIDs: [pDefault, pPocket], isInteractiveGUI: true, now: t0.addingTimeInterval(1.0)) { id in
            calls[id, default: 0] += 1
            return .found("pw-\(id.uuidString.prefix(4))")
        }
        #expect(calls[pPocket] == 1)
        #expect(calls[pDefault] == 1)
        #expect(sm.hasPreloadedAllProfilesInGUI == false)
        let pendingDelay = sm.nextCooldownRetryDelaySec(now: t0.addingTimeInterval(1.0))
        #expect(pendingDelay != nil && abs((pendingDelay ?? 0) - 2.0) < 0.01)

        // Even if loader returns .deferredBySystem when cooldown expires, nextCooldownRetryDelaySec becomes nil (no loop).
        _ = sm.loadActiveProfile(id: pDefault, isInteractiveGUI: true, now: t0.addingTimeInterval(3.1)) { id in
            calls[id, default: 0] += 1
            return .deferredBySystem(-25_308)
        }
        #expect(calls[pDefault] == 2)
        #expect(sm.nextCooldownRetryDelaySec(now: t0.addingTimeInterval(3.1)) == nil)

        // At t0 + 6.2s, cooldown expires and pDefault unlocks; watchdog resumes cleanly.
        _ = sm.preloadAllProfilesIfNeeded(profileIDs: [pDefault, pPocket], isInteractiveGUI: true, now: t0.addingTimeInterval(6.2)) { id in
            calls[id, default: 0] += 1
            return .found("pw-default")
        }
        let (readyEval, _) = sm.loadActiveProfile(id: pDefault, isInteractiveGUI: true, now: t0.addingTimeInterval(6.2)) { _ in
            Issue.record("Expected memory cache hit after GUI preload")
            return .notFound
        }
        #expect(readyEval.password == "pw-default")
        #expect(sm.hasPreloadedAllProfilesInGUI == true)
        #expect(sm.nextCooldownRetryDelaySec(now: t0.addingTimeInterval(6.2)) == nil)
        #expect(sm.shouldResumeWatchdog(isCredentialReady: true, isWatchdogRunning: false, autoStart: true, userStoppedWatchdog: false) == true)
    }

    @Test("Manually started watchdog with autoStart=false resumes after system sleep, while user-stopped watchdog stays off")
    func testWatchdogPausedBySystemResumesWhenAutoStartOff() {
        var sm = ProfileCredentialStateMachine(initialSSID: "Pocket_5G")
        // User manually started watchdog while autoStart == false.
        sm.noteWatchdogStarted()
        sm.noteSystemWillSleep(currentSSID: "Pocket_5G", isWatchdogRunning: true)
        #expect(sm.watchdogPausedBySystem == true)
        #expect(sm.isSystemSleeping == true)
        #expect(sm.shouldResumeWatchdog(isCredentialReady: true, isWatchdogRunning: false, autoStart: false, userStoppedWatchdog: false) == false)

        sm.noteSystemDidWake(currentSSID: "Pocket_5G")
        #expect(sm.isSystemSleeping == false)
        #expect(sm.shouldResumeWatchdog(isCredentialReady: true, isWatchdogRunning: false, autoStart: false, userStoppedWatchdog: false) == true)

        sm.noteWatchdogStarted()
        #expect(sm.watchdogPausedBySystem == false)

        // Now user explicitly stops watchdog before next sleep -> stays off on wake.
        sm.noteUserStoppedWatchdog()
        sm.noteSystemWillSleep(currentSSID: "Pocket_5G", isWatchdogRunning: false)
        sm.noteSystemDidWake(currentSSID: "Pocket_5G")
        #expect(sm.shouldResumeWatchdog(isCredentialReady: true, isWatchdogRunning: false, autoStart: false, userStoppedWatchdog: true) == false)
        #expect(sm.shouldResumeWatchdog(isCredentialReady: true, isWatchdogRunning: false, autoStart: true, userStoppedWatchdog: true) == false)
    }

    @Test("needsSessionReclaim is preserved across early DHCP transportError, triggered on awake rejoin, and never set on wake")
    func testSessionReclaimScopingAndTransportRetry() {
        let p1 = UUID()
        let p2 = UUID()
        let t0 = Date(timeIntervalSince1970: 1_700_002_000)

        var sm = ProfileCredentialStateMachine(initialSSID: "Pocket_5G")
        // Cold start allows initial reclaim; early DHCP transportError preserves it for the next poll.
        #expect(sm.effectiveReclaimFlag(silentPoll: true) == true)
        sm.noteRouterInteractionResult(error: .transportError("No route to host"))
        #expect(sm.effectiveReclaimFlag(silentPoll: true) == true)

        // First HTTP response clears needsSessionReclaim.
        sm.noteRouterInteractionResult(error: nil)
        #expect(sm.effectiveReclaimFlag(silentPoll: true) == false)

        // System sleep -> link drops -> wakes on SAME SSID within wake grace: P1 refreshes, but NEVER sets needsSessionReclaim.
        sm.noteSystemWillSleep(currentSSID: "Pocket_5G", isWatchdogRunning: true)
        _ = sm.noteSSIDChanged(nil, matchedProfileID: nil, activeProfileID: p1, autoMatchEnabled: true, now: t0)
        sm.noteSystemDidWake(currentSSID: nil, now: t0.addingTimeInterval(2))
        let wakeRejoin = sm.noteSSIDChanged("Pocket_5G", matchedProfileID: p1, activeProfileID: p1, autoMatchEnabled: true, now: t0.addingTimeInterval(4))
        #expect(wakeRejoin.shouldRefreshSameProfile == true)
        #expect(wakeRejoin.shouldSelectProfileID == nil)
        #expect(sm.effectiveReclaimFlag(silentPoll: true) == false)

        // Awake Wi-Fi drop and reconnect to same profile (P1 while awake): refreshes AND enables one reclaim.
        _ = sm.noteSSIDChanged(nil, matchedProfileID: nil, activeProfileID: p1, autoMatchEnabled: true, now: t0.addingTimeInterval(30))
        let awakeRejoin = sm.noteSSIDChanged("Pocket_5G", matchedProfileID: p1, activeProfileID: p1, autoMatchEnabled: true, now: t0.addingTimeInterval(35))
        #expect(awakeRejoin.shouldRefreshSameProfile == true)
        #expect(sm.effectiveReclaimFlag(silentPoll: true) == true)
        sm.noteRouterInteractionResult(error: .duplicateUser)
        #expect(sm.effectiveReclaimFlag(silentPoll: true) == false)

        // Switching to another profile sets needsSessionReclaim.
        let switchDecision = sm.noteSSIDChanged("Home_CPE", matchedProfileID: p2, activeProfileID: p1, autoMatchEnabled: true, now: t0.addingTimeInterval(40))
        #expect(switchDecision.shouldSelectProfileID == p2)
        #expect(sm.effectiveReclaimFlag(silentPoll: true) == true)
    }

    @Test("Watchdog clamps anomalous cross-sleep probe elapsedMs to endpoint timeout ceiling")
    func testWatchdogClampsCrossSleepProbeDuration() async {
        // Simulate a socket stall reporting 833_448ms on round 2 (as observed at 08:33:03 across sleep).
        // With timeoutSec=4 and recheckIntervalSec=5, round 2 may only advance failingSec by 5 + 4 = 9s (not 838s!),
        // so recovering on round 3 cancels reconnect cleanly without false trigger.
        // Round 0 passes the start-up warm-up; the outage starts on round 1.
        let prober = ScriptedProber(roundResults: [true, false, false, true], elapsedMs: 833_448)
        let router = MockReconnectRouter()
        var cfg = WatchdogConfig(autoReconnectEnabled: true, failureWindowSec: 60, recheckIntervalSec: 5)
        cfg.endpoints = [WatchdogEndpoint(name: "Test", urlString: "https://example.invalid", timeoutSec: 4)]

        let collector = PhaseCollector()
        let task = Task {
            await WatchdogRunner(sleep: Self.fastSleep).run(config: cfg, prober: prober, router: router) { event in
                await collector.record(event)
            }
        }
        await Self.waitUntil { await prober.completedRounds >= 5 }
        task.cancel()
        await task.value

        #expect(await router.reconnectCount == 0)
        let phases = await collector.phases
        #expect(phases.contains(.confirming(elapsedSec: 0, windowSec: 60)))
        #expect(phases.contains(.confirming(elapsedSec: 9, windowSec: 60)))
        #expect(!phases.contains(.reconnecting))
    }

    @Test("WiFiOnlyLifecycleStateMachine suspends immediately, escalates roam grace to definite leave, and ignores unfocused windows")
    func testWiFiOnlyLifecycleStateMachine() {
        // 1. Manual launch on unbound Wi-Fi stays active and never schedules auto-quit.
        var manual = WiFiOnlyLifecycleStateMachine(launchedByWiFiTrigger: false)
        let manualEval = manual.evaluate(
            wifiOnlyLaunch: true,
            currentSSID: "CoffeeShop_WiFi",
            isWiFiPoweredOn: true,
            isBoundWiFiMatched: false
        )
        #expect(manual.sawBoundWiFi == false)
        #expect(manualEval == WiFiOnlyLifecycleEvaluation(isSuspendedOutsideBoundWiFi: false, timerAction: .none))

        // 2. Launch via `--launched-by-wifi-trigger` marks sawBoundWiFi=true even if SSID is momentarily nil,
        //    then cancels timer cleanly once bound SSID resolves.
        var triggered = WiFiOnlyLifecycleStateMachine(launchedByWiFiTrigger: true)
        let initNilEval = triggered.evaluate(
            wifiOnlyLaunch: true,
            currentSSID: nil,
            isWiFiPoweredOn: true,
            isBoundWiFiMatched: false
        )
        #expect(triggered.sawBoundWiFi == true)
        #expect(initNilEval == WiFiOnlyLifecycleEvaluation(isSuspendedOutsideBoundWiFi: true, timerAction: .startTimer(.roamGrace)))
        #expect(WiFiLeaveQuitTier.roamGrace.delay == .seconds(8))

        let joinedEval = triggered.evaluate(
            wifiOnlyLaunch: true,
            currentSSID: "Pocket_5G",
            isWiFiPoweredOn: true,
            isBoundWiFiMatched: true
        )
        #expect(joinedEval == WiFiOnlyLifecycleEvaluation(isSuspendedOutsideBoundWiFi: false, timerAction: .cancelTimer))

        // 3. Leaving bound Wi-Fi: nil SSID starts 8s roamGrace -> switching to known unbound SSID escalates to 1.5s definiteLeave,
        //    and subsequent nil/unbound events never restart or lengthen the 1.5s timer.
        let dropToNil = triggered.evaluate(
            wifiOnlyLaunch: true,
            currentSSID: nil,
            isWiFiPoweredOn: true,
            isBoundWiFiMatched: false
        )
        #expect(dropToNil == WiFiOnlyLifecycleEvaluation(isSuspendedOutsideBoundWiFi: true, timerAction: .startTimer(.roamGrace)))

        let switchToOther = triggered.evaluate(
            wifiOnlyLaunch: true,
            currentSSID: "Home_WiFi",
            isWiFiPoweredOn: true,
            isBoundWiFiMatched: false
        )
        #expect(switchToOther == WiFiOnlyLifecycleEvaluation(isSuspendedOutsideBoundWiFi: true, timerAction: .startTimer(.definiteLeave)))
        #expect(WiFiLeaveQuitTier.definiteLeave.delay == .milliseconds(1500))

        let briefNilBetweenUnbound = triggered.evaluate(
            wifiOnlyLaunch: true,
            currentSSID: nil,
            isWiFiPoweredOn: true,
            isBoundWiFiMatched: false
        )
        #expect(briefNilBetweenUnbound == WiFiOnlyLifecycleEvaluation(isSuspendedOutsideBoundWiFi: true, timerAction: .none))

        // 4. Unfocused background dashboard does NOT block auto-quit; focused dashboard / open popover defers until unfocused.
        #expect(WiFiOnlyLifecycleStateMachine.shouldBlockAutoQuit(isPopoverShown: false, isDashboardVisible: true, isAppActive: false) == false)
        #expect(WiFiOnlyLifecycleStateMachine.shouldBlockAutoQuit(isPopoverShown: false, isDashboardVisible: true, isAppActive: true) == true)
        #expect(WiFiOnlyLifecycleStateMachine.shouldBlockAutoQuit(isPopoverShown: true, isDashboardVisible: false, isAppActive: false) == true)

        #expect(triggered.timerDidFire(wifiOnlyLaunch: true, isBoundWiFiMatched: false, isBlockingAutoQuit: true) == false)
        #expect(triggered.quitDeferredByBlockingUI == true)
        #expect(triggered.noteBlockingUIChanged(isBlockingAutoQuit: true, wifiOnlyLaunch: true, isBoundWiFiMatched: false) == false)
        #expect(triggered.noteBlockingUIChanged(isBlockingAutoQuit: false, wifiOnlyLaunch: true, isBoundWiFiMatched: false) == true)

        // 5. Turning Wi-Fi power off from roamGrace also escalates immediately to 1.5s definiteLeave.
        var powerOffSM = WiFiOnlyLifecycleStateMachine(launchedByWiFiTrigger: true)
        _ = powerOffSM.evaluate(wifiOnlyLaunch: true, currentSSID: nil, isWiFiPoweredOn: true, isBoundWiFiMatched: false)
        let powerOffEval = powerOffSM.evaluate(wifiOnlyLaunch: true, currentSSID: nil, isWiFiPoweredOn: false, isBoundWiFiMatched: false)
        #expect(powerOffEval == WiFiOnlyLifecycleEvaluation(isSuspendedOutsideBoundWiFi: true, timerAction: .startTimer(.definiteLeave)))
        #expect(powerOffSM.timerDidFire(wifiOnlyLaunch: true, isBoundWiFiMatched: false, isBlockingAutoQuit: false) == true)

        // 6. If bound Wi-Fi rejoins while UI was deferring auto-quit, closing/unfocusing UI does not quit and clears suspension.
        var deferredRejoin = WiFiOnlyLifecycleStateMachine(launchedByWiFiTrigger: true)
        _ = deferredRejoin.evaluate(wifiOnlyLaunch: true, currentSSID: "Other_WiFi", isWiFiPoweredOn: true, isBoundWiFiMatched: false)
        #expect(deferredRejoin.timerDidFire(wifiOnlyLaunch: true, isBoundWiFiMatched: false, isBlockingAutoQuit: true) == false)
        #expect(deferredRejoin.isSuspendedOutsideBoundWiFi == true)
        #expect(deferredRejoin.noteBlockingUIChanged(isBlockingAutoQuit: false, wifiOnlyLaunch: true, isBoundWiFiMatched: true) == false)
        #expect(deferredRejoin.isSuspendedOutsideBoundWiFi == false)
    }

    @Test("WiFiTriggerPollPolicy grants 4.5s association window on unbound-to-nil transition and caps XPC extensions at 12s")
    func testWiFiTriggerPollPolicy() {
        let t0 = ContinuousClock.now

        // 1. Direct switch from unbound Wi-Fi -> nil (associating) -> bound Wi-Fi:
        //    t=0 sees old unbound SSID (1.2s burst), t=300ms transitions to nil and must receive full 4.5s association window.
        var policy = WiFiTriggerPollPolicy(startedAt: t0)
        #expect(policy.evaluateEvent(result: .retryBriefBurst("Wi-Fi not bound"), isInitial: true, now: t0) == .scheduleNextTick)
        #expect(policy.pollDeadline == t0 + .milliseconds(1200))
        #expect(policy.grantedAssociationWindow == false)

        let t300 = t0 + .milliseconds(300)
        #expect(policy.evaluateTick(result: .retryWhileAssociating("no Wi-Fi name available"), now: t300) == .scheduleNextTick)
        #expect(policy.grantedAssociationWindow == true)
        #expect(policy.pollDeadline == t300 + .milliseconds(4500))

        // Still associating at t=2.1s -> must NOT abort prematurely.
        let t2100 = t0 + .milliseconds(2100)
        #expect(policy.evaluateTick(result: .retryWhileAssociating("no Wi-Fi name available"), now: t2100) == .scheduleNextTick)

        // Bound SSID resolves at t=2.4s -> finishes and launches immediately.
        let t2400 = t0 + .milliseconds(2400)
        #expect(policy.evaluateTick(result: .terminal("bound Wi-Fi, launched app"), now: t2400) == .finish("bound Wi-Fi, launched app"))

        // 2. Follow-up XPC network_change events extend deadline, clamped strictly to the 12s hard cap.
        var burstPolicy = WiFiTriggerPollPolicy(startedAt: t0)
        _ = burstPolicy.evaluateEvent(result: .retryWhileAssociating("no Wi-Fi name available"), isInitial: true, now: t0)
        #expect(burstPolicy.pollDeadline == t0 + .milliseconds(4500))

        let t9s = t0 + .seconds(9)
        #expect(burstPolicy.evaluateEvent(result: .retryWhileAssociating("no Wi-Fi name available"), isInitial: false, now: t9s) == .scheduleNextTick)
        #expect(burstPolicy.pollDeadline == t0 + .seconds(12))

        let t12s = t0 + .seconds(12)
        #expect(burstPolicy.evaluateTick(result: .retryWhileAssociating("no Wi-Fi name available"), now: t12s) == .finish("no Wi-Fi name available, not launching"))
    }

    @Test("WiFiTriggerPollPolicy.evaluateStep preserves quit suppression across transient nil roam and clears on genuine leave")
    func testWiFiTriggerSuppressionLifecycle() {
        let t0 = ContinuousClock.now
        let profiles = [
            RouterProfile(name: "随身路由 A", routerURLString: "http://192.168.0.1", wifiSSIDs: ["Pocket_5G"]),
            RouterProfile(name: "备用路由 B", routerURLString: "http://192.168.8.1", wifiSSIDs: ["Office_CPE"])
        ]

        // 1. Transient BSSID roam on the same SSID the user explicitly quit on:
        //    tick 0 (t=0ms) sees poweredOn=true, ssid=nil -> must NOT clear suppression;
        //    tick 1 (t=300ms) resolves back to "Pocket_5G" -> must NOT launch and must keep suppression.
        var roamPolicy = WiFiTriggerPollPolicy(startedAt: t0)
        var roamSuppressed: String? = "Pocket_5G"
        var launchCount = 0
        #expect(
            roamPolicy.evaluateStep(
                wifiOnlyLaunch: true,
                poweredOn: true,
                rawSSID: nil,
                profiles: profiles,
                suppressedSSID: &roamSuppressed,
                isInitialEvent: true,
                now: t0,
                performLaunch: {
                    launchCount += 1
                    return "bound Wi-Fi, launched app"
                }
            ) == .scheduleNextTick
        )
        #expect(roamSuppressed == "Pocket_5G")
        #expect(launchCount == 0)

        #expect(
            roamPolicy.evaluateStep(
                wifiOnlyLaunch: true,
                poweredOn: true,
                rawSSID: "  Pocket_5G \n",
                profiles: profiles,
                suppressedSSID: &roamSuppressed,
                isInitialEvent: nil,
                now: t0 + .milliseconds(300),
                performLaunch: {
                    launchCount += 1
                    return "bound Wi-Fi, launched app"
                }
            ) == .finish("bound Wi-Fi, but user quit on it; not launching")
        )
        #expect(roamSuppressed == "Pocket_5G")
        #expect(launchCount == 0)

        // 2. Genuine disconnect with Wi-Fi powered on (e.g. walked out of range / router powered down):
        //    suppression stays intact while associating, then clears once the 4.5s association window finishes still with ssid=nil,
        //    allowing the next join of "Pocket_5G" to launch again.
        var disconnectPolicy = WiFiTriggerPollPolicy(startedAt: t0)
        var disconnectSuppressed: String? = "Pocket_5G"
        #expect(
            disconnectPolicy.evaluateStep(
                wifiOnlyLaunch: true,
                poweredOn: true,
                rawSSID: nil,
                profiles: profiles,
                suppressedSSID: &disconnectSuppressed,
                isInitialEvent: true,
                now: t0,
                performLaunch: {
                    launchCount += 1
                    return "bound Wi-Fi, launched app"
                }
            ) == .scheduleNextTick
        )
        #expect(disconnectSuppressed == "Pocket_5G")

        #expect(
            disconnectPolicy.evaluateStep(
                wifiOnlyLaunch: true,
                poweredOn: true,
                rawSSID: "   ",
                profiles: profiles,
                suppressedSSID: &disconnectSuppressed,
                isInitialEvent: nil,
                now: t0 + .milliseconds(4200),
                performLaunch: {
                    launchCount += 1
                    return "bound Wi-Fi, launched app"
                }
            ) == .scheduleNextTick
        )
        #expect(disconnectSuppressed == "Pocket_5G")

        #expect(
            disconnectPolicy.evaluateStep(
                wifiOnlyLaunch: true,
                poweredOn: true,
                rawSSID: nil,
                profiles: profiles,
                suppressedSSID: &disconnectSuppressed,
                isInitialEvent: nil,
                now: t0 + .milliseconds(4500),
                performLaunch: {
                    launchCount += 1
                    return "bound Wi-Fi, launched app"
                }
            ) == .finish("no Wi-Fi name available, not launching")
        )
        #expect(disconnectSuppressed == nil)
        #expect(launchCount == 0)

        var rejoinPolicy = WiFiTriggerPollPolicy(startedAt: t0 + .seconds(10))
        #expect(
            rejoinPolicy.evaluateStep(
                wifiOnlyLaunch: true,
                poweredOn: true,
                rawSSID: "Pocket_5G",
                profiles: profiles,
                suppressedSSID: &disconnectSuppressed,
                isInitialEvent: true,
                now: t0 + .seconds(10),
                performLaunch: {
                    launchCount += 1
                    return "bound Wi-Fi, launched app"
                }
            ) == .finish("bound Wi-Fi, launched app")
        )
        #expect(launchCount == 1)

        // 3. Turning Wi-Fi power off clears suppression immediately on tick 0 (even if rawSSID had cached text).
        var powerOffPolicy = WiFiTriggerPollPolicy(startedAt: t0)
        var powerOffSuppressed: String? = "Pocket_5G"
        #expect(
            powerOffPolicy.evaluateStep(
                wifiOnlyLaunch: true,
                poweredOn: false,
                rawSSID: "Pocket_5G",
                profiles: profiles,
                suppressedSSID: &powerOffSuppressed,
                isInitialEvent: true,
                now: t0,
                performLaunch: {
                    launchCount += 1
                    return "bound Wi-Fi, launched app"
                }
            ) == .finish("Wi-Fi powered off, not launching")
        )
        #expect(powerOffSuppressed == nil)
        #expect(launchCount == 1)

        // 4. Switching to an unbound SSID clears suppression immediately; switching to another bound SSID clears suppression and launches.
        var switchUnboundPolicy = WiFiTriggerPollPolicy(startedAt: t0)
        var switchSuppressed: String? = "Pocket_5G"
        #expect(
            switchUnboundPolicy.evaluateStep(
                wifiOnlyLaunch: true,
                poweredOn: true,
                rawSSID: "Home_WiFi",
                profiles: profiles,
                suppressedSSID: &switchSuppressed,
                isInitialEvent: true,
                now: t0,
                performLaunch: {
                    launchCount += 1
                    return "bound Wi-Fi, launched app"
                }
            ) == .scheduleNextTick
        )
        #expect(switchSuppressed == nil)
        #expect(launchCount == 1)

        var switchOtherBoundPolicy = WiFiTriggerPollPolicy(startedAt: t0)
        var otherBoundSuppressed: String? = "Pocket_5G"
        #expect(
            switchOtherBoundPolicy.evaluateStep(
                wifiOnlyLaunch: true,
                poweredOn: true,
                rawSSID: "Office_CPE",
                profiles: profiles,
                suppressedSSID: &otherBoundSuppressed,
                isInitialEvent: true,
                now: t0,
                performLaunch: {
                    launchCount += 1
                    return "bound Wi-Fi, launched app"
                }
            ) == .finish("bound Wi-Fi, launched app")
        )
        #expect(otherBoundSuppressed == nil)
        #expect(launchCount == 2)

        // 5. Stale cached SSID on initial network_change when user walks out of range / powers off router:
        //    t=0ms still reads cached "Pocket_5G" (polls brief burst instead of exiting prematurely),
        //    t=300ms transitions to nil (grants 4.5s association window), t=4800ms finishes still nil -> lifts suppression.
        var cachedLeavePolicy = WiFiTriggerPollPolicy(startedAt: t0)
        var cachedLeaveSuppressed: String? = "Pocket_5G"
        #expect(
            cachedLeavePolicy.evaluateStep(
                wifiOnlyLaunch: true,
                poweredOn: true,
                rawSSID: "Pocket_5G",
                profiles: profiles,
                suppressedSSID: &cachedLeaveSuppressed,
                isInitialEvent: true,
                now: t0,
                performLaunch: {
                    launchCount += 1
                    return "bound Wi-Fi, launched app"
                }
            ) == .scheduleNextTick
        )
        #expect(cachedLeaveSuppressed == "Pocket_5G")
        #expect(
            cachedLeavePolicy.evaluateStep(
                wifiOnlyLaunch: true,
                poweredOn: true,
                rawSSID: nil,
                profiles: profiles,
                suppressedSSID: &cachedLeaveSuppressed,
                isInitialEvent: nil,
                now: t0 + .milliseconds(300),
                performLaunch: {
                    launchCount += 1
                    return "bound Wi-Fi, launched app"
                }
            ) == .scheduleNextTick
        )
        #expect(cachedLeaveSuppressed == "Pocket_5G")
        #expect(
            cachedLeavePolicy.evaluateStep(
                wifiOnlyLaunch: true,
                poweredOn: true,
                rawSSID: nil,
                profiles: profiles,
                suppressedSSID: &cachedLeaveSuppressed,
                isInitialEvent: nil,
                now: t0 + .milliseconds(4800),
                performLaunch: {
                    launchCount += 1
                    return "bound Wi-Fi, launched app"
                }
            ) == .finish("no Wi-Fi name available, not launching")
        )
        #expect(cachedLeaveSuppressed == nil)
        #expect(launchCount == 2)

        // 6. Case-insensitive roam back to same SSID ("pocket_5g") keeps suppression;
        //    and a 100ms nil blip truncated by the 12s hardCapDeadline must NOT lift suppression prematurely.
        var hardCapRoamPolicy = WiFiTriggerPollPolicy(startedAt: t0)
        var hardCapSuppressed: String? = "Pocket_5G"
        #expect(
            hardCapRoamPolicy.evaluateStep(
                wifiOnlyLaunch: true,
                poweredOn: true,
                rawSSID: "pocket_5g",
                profiles: profiles,
                suppressedSSID: &hardCapSuppressed,
                isInitialEvent: true,
                now: t0,
                performLaunch: {
                    launchCount += 1
                    return "bound Wi-Fi, launched app"
                }
            ) == .scheduleNextTick
        )
        #expect(hardCapSuppressed == "Pocket_5G")
        #expect(
            hardCapRoamPolicy.evaluateStep(
                wifiOnlyLaunch: true,
                poweredOn: true,
                rawSSID: nil,
                profiles: profiles,
                suppressedSSID: &hardCapSuppressed,
                isInitialEvent: false,
                now: t0 + .milliseconds(11900),
                performLaunch: {
                    launchCount += 1
                    return "bound Wi-Fi, launched app"
                }
            ) == .scheduleNextTick
        )
        #expect(
            hardCapRoamPolicy.evaluateStep(
                wifiOnlyLaunch: true,
                poweredOn: true,
                rawSSID: nil,
                profiles: profiles,
                suppressedSSID: &hardCapSuppressed,
                isInitialEvent: nil,
                now: t0 + .seconds(12),
                performLaunch: {
                    launchCount += 1
                    return "bound Wi-Fi, launched app"
                }
            ) == .finish("no Wi-Fi name available, not launching")
        )
        #expect(hardCapSuppressed == "Pocket_5G")
        #expect(launchCount == 2)
    }

    @Test("DarwinNotificationToken registered from @MainActor delivers on background queue without actor trap")
    @MainActor
    func testDarwinNotificationFromMainActorDeliversOnBackgroundQueue() async throws {
        let queue = DispatchQueue(label: "com.zte.routerbar.test.notify")
        let queueKey = DispatchSpecificKey<Bool>()
        queue.setSpecific(key: queueKey, value: true)
        let name = "self.com.zte.routerbar.test.\(UUID().uuidString)"
        let stream = AsyncStream<Bool> { continuation in
            let token = DarwinNotificationToken.register(name: name, queue: queue) {
                continuation.yield(DispatchQueue.getSpecific(key: queueKey) == true)
            }
            guard let token else {
                Issue.record("DarwinNotificationToken.register failed for in-process notification")
                continuation.finish()
                return
            }
            continuation.onTermination = { _ in
                _ = token
            }
            let postStatus = notify_post(name)
            if postStatus != UInt32(NOTIFY_STATUS_OK) {
                Issue.record("notify_post returned status \(postStatus)")
                continuation.finish()
            }
        }

        let deliveredOnTargetQueue = await withTaskGroup(of: Bool?.self) { group in
            group.addTask {
                for await value in stream {
                    return value
                }
                return nil
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(3))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
        #expect(deliveredOnTargetQueue == true)
    }
}

private actor EndpointCallCounter {
    private var counts: [UUID: Int] = [:]

    func increment(_ id: UUID) {
        counts[id, default: 0] += 1
    }

    func count(for id: UUID) -> Int {
        counts[id, default: 0]
    }
}

private actor CountingProber: EndpointProbing {
    let counter: EndpointCallCounter

    init(counter: EndpointCallCounter) {
        self.counter = counter
    }

    func check(_ endpoint: WatchdogEndpoint) async -> EndpointProbeOutcome {
        await counter.increment(endpoint.id)
        return EndpointProbeOutcome(
            id: endpoint.id,
            name: endpoint.displayTitle,
            urlString: endpoint.urlString,
            weight: endpoint.weight,
            reachable: true,
            statusCode: 204,
            elapsedMs: 10
        )
    }
}

private actor SleepRecorder {
    private(set) var durations: [Duration] = []

    func record(_ duration: Duration) {
        durations.append(duration)
    }
}

/// One probe call per scripted round (single-endpoint configs); calls past the script are healthy.
/// Rounds listed in `localDownRounds` fail with `localIssue`.
private actor ScriptedProber: EndpointProbing {
    private var roundResults: [Bool]
    private let elapsedMs: Int
    private let localDownRounds: Set<Int>
    private let localIssue: ProbeLocalIssue
    private(set) var completedRounds = 0

    init(roundResults: [Bool], elapsedMs: Int = 12, localDownRounds: Set<Int> = [], localIssue: ProbeLocalIssue = .networkDown) {
        self.roundResults = roundResults
        self.elapsedMs = elapsedMs
        self.localDownRounds = localDownRounds
        self.localIssue = localIssue
    }

    func check(_ endpoint: WatchdogEndpoint) async -> EndpointProbeOutcome {
        let idx = completedRounds
        completedRounds += 1
        let localDown = localDownRounds.contains(idx)
        let ok = !localDown && (idx < roundResults.count ? roundResults[idx] : true)
        return EndpointProbeOutcome(
            id: endpoint.id,
            name: endpoint.displayTitle,
            urlString: endpoint.urlString,
            weight: endpoint.weight,
            reachable: ok,
            statusCode: ok ? 204 : nil,
            elapsedMs: elapsedMs,
            errorMessage: ok ? nil : (localDown ? "simulated: not connected to internet" : "simulated failure"),
            localIssue: localDown ? localIssue : nil
        )
    }
}

/// Per-endpoint scripts keyed by endpoint id; calls past an endpoint's script (or unscripted endpoints) are healthy.
private actor PerEndpointScriptedProber: EndpointProbing {
    private let scripts: [UUID: [Bool]]
    private let localIssue: ProbeLocalIssue?
    private var calls: [UUID: Int] = [:]

    init(scripts: [UUID: [Bool]], localIssue: ProbeLocalIssue? = nil) {
        self.scripts = scripts
        self.localIssue = localIssue
    }

    func callCount(for id: UUID) -> Int {
        calls[id, default: 0]
    }

    func check(_ endpoint: WatchdogEndpoint) async -> EndpointProbeOutcome {
        let idx = calls[endpoint.id, default: 0]
        calls[endpoint.id] = idx + 1
        let script = scripts[endpoint.id] ?? []
        let ok = idx < script.count ? script[idx] : true
        return EndpointProbeOutcome(
            id: endpoint.id,
            name: endpoint.displayTitle,
            urlString: endpoint.urlString,
            weight: endpoint.weight,
            reachable: ok,
            statusCode: ok ? 204 : nil,
            elapsedMs: 12,
            errorMessage: ok ? nil : "simulated failure",
            localIssue: ok ? nil : localIssue
        )
    }
}

/// Throws the scripted errors on the first calls, then reports connected.
private actor MockReconnectRouter: RouterReconnecting {
    private(set) var reconnectCount = 0
    private var scriptedErrors: [ZTERouterError]

    init(errors: [ZTERouterError] = []) {
        self.scriptedErrors = errors
    }

    func reconnectInternet() async throws -> WANConnectionState {
        reconnectCount += 1
        if !scriptedErrors.isEmpty {
            throw scriptedErrors.removeFirst()
        }
        return .connected(rawStatus: "ipv4_ipv6_connected")
    }
}

private actor PhaseCollector {
    private(set) var phases: [WatchdogPhase] = []
    private(set) var autoTriggerCount = 0
    private(set) var autoFinishCount = 0
    private(set) var autoFailCount = 0
    private(set) var probeFailureCount = 0
    private(set) var triggerReasons: [String] = []
    private(set) var verifiedRecovered: [Bool] = []
    private(set) var verifiedElapsed: [Int] = []
    private(set) var logMessages: [String] = []
    private(set) var roundOutcomeCounts: [Int] = []
    /// Ordered "phase:<label>", "round" and "log:<message>" entries for ordering assertions.
    private(set) var trace: [String] = []

    func record(_ event: WatchdogEvent) {
        switch event {
        case .probeFailureDetected:
            probeFailureCount += 1
        case let .phaseChanged(phase):
            phases.append(phase)
            trace.append("phase:\(phase.displayLabel)")
        case let .probeRoundCompleted(outcomes, _):
            roundOutcomeCounts.append(outcomes.count)
            trace.append("round")
        case let .autoReconnectTriggered(reason):
            autoTriggerCount += 1
            triggerReasons.append(reason)
        case .autoReconnectFinished:
            autoFinishCount += 1
        case .autoReconnectFailed:
            autoFailCount += 1
        case let .reconnectVerified(recovered, elapsedSec):
            verifiedRecovered.append(recovered)
            verifiedElapsed.append(elapsedSec)
        case let .log(entry):
            logMessages.append(entry.message)
            trace.append("log:\(entry.message)")
        }
    }
}

private actor MockTransport: HTTPTransport {
    var capturedRequests: [URLRequest] = []
    private var loggedIn = false
    private var wanConnected = true
    private let rejectLogin: Bool
    private var simulateKickedOutBeforeDisconnect: Bool
    private var occupiedByOtherSession: Bool
    private let omitLoginfoInStatusQuery: Bool

    init(
        rejectLogin: Bool = false,
        simulateKickedOutBeforeDisconnect: Bool = false,
        simulateDuplicateUntilLogout: Bool = false,
        omitLoginfoInStatusQuery: Bool = false
    ) {
        self.rejectLogin = rejectLogin
        self.simulateKickedOutBeforeDisconnect = simulateKickedOutBeforeDisconnect
        self.occupiedByOtherSession = simulateDuplicateUntilLogout
        self.omitLoginfoInStatusQuery = omitLoginfoInStatusQuery
    }

    func expireSession() {
        loggedIn = false
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        capturedRequests.append(request)
        let url = request.url!
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!

        if request.httpMethod == "GET" {
            let comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
            let cmd = comps?.queryItems?.first(where: { $0.name == "cmd" })?.value ?? ""

            var payload: [String: Any] = [:]
            if cmd == "loginfo" {
                payload["loginfo"] = loggedIn ? "ok" : ""
            } else if cmd == "ppp_status" {
                payload["ppp_status"] = wanConnected ? "ipv4_ipv6_connected" : "ppp_disconnected"
            } else if cmd == "station_list" {
                payload["station_list"] = [
                    ["interfacetype": "WIFI5", "ip_addr": "192.168.8.47", "connect_time": "100", "ssid_index": "2", "mac_addr": "00:00:5E:00:53:01", "hostname": "dev-1"],
                    ["interfacetype": "WIFI5", "ip_addr": "192.168.8.48", "connect_time": "200", "ssid_index": "1", "mac_addr": "00:00:5E:00:53:02", "hostname": "dev-2"]
                ]
            } else if cmd == "lan_station_list" {
                payload["lan_station_list"] = [
                    ["interfacetype": "", "ip_addr": "192.168.8.50", "connect_time": "300", "ssid_index": "", "mac_addr": "00:00:5E:00:53:03", "hostname": "lan-1"]
                ]
            } else {
                for key in cmd.split(separator: ",").map(String.init) {
                    switch key {
                    case "wa_inner_version": payload[key] = "BD_FLYMODEMMU5120V1.0.1B12"
                    case "cr_version": payload[key] = ""
                    case "RD": payload[key] = "MOCK_RD_123"
                    case "LD": payload[key] = "MOCK_LD_456"
                    case "modem_main_state": payload[key] = "modem_init_complete"
                    case "network_type": payload[key] = "SA"
                    case "wifi_access_sta_num": payload[key] = "6"
                    case "wifi_chip1_ssid1_access_sta_num": payload[key] = "1"
                    case "wifi_chip2_ssid1_access_sta_num": payload[key] = "5"
                    case "ppp_status": payload[key] = wanConnected ? "ipv4_ipv6_connected" : "ppp_disconnected"
                    case "loginfo": payload[key] = (loggedIn && !omitLoginfoInStatusQuery) ? "ok" : ""
                    default: payload[key] = ""
                    }
                }
            }
            let data = try JSONSerialization.data(withJSONObject: payload)
            return (data, response)
        }

        let body = String(data: request.httpBody ?? Data(), encoding: .utf8) ?? ""
        let params = parseFormBody(body)
        let goformId = params["goformId"] ?? ""

        let result: String
        switch goformId {
        case "LOGIN":
            if rejectLogin {
                result = "3"
            } else if occupiedByOtherSession {
                result = "2"
            } else {
                loggedIn = true
                result = "0"
            }
        case "LOGOUT":
            occupiedByOtherSession = false
            loggedIn = false
            result = "success"
        case "DISCONNECT_NETWORK":
            if simulateKickedOutBeforeDisconnect {
                simulateKickedOutBeforeDisconnect = false
                loggedIn = false
                result = "failure"
            } else {
                wanConnected = false
                result = "success"
            }
        case "CONNECT_NETWORK":
            wanConnected = true
            result = "success"
        default:
            result = "success"
        }

        let json = try JSONSerialization.data(withJSONObject: ["result": result])
        return (json, response)
    }

    private func parseFormBody(_ body: String) -> [String: String] {
        var result: [String: String] = [:]
        for pair in body.split(separator: "&") {
            let parts = pair.split(separator: "=", maxSplits: 1).map(String.init)
            if parts.count == 2 {
                result[parts[0]] = parts[1].removingPercentEncoding ?? parts[1]
            }
        }
        return result
    }
}

/// Loopback HTTP proxy that answers only the first request of each connection and then leaves the connection
/// open, like a kept-alive one whose path has died. Without a status it never answers at all.
private final class StubProxy: Sendable {
    let port: Int
    private let fd: Int32
    private let received = OSAllocatedUnfairLock<[[String]]>(initialState: [])

    /// Request lines in arrival order, grouped by connection.
    var requestLines: [[String]] { received.withLock { $0 } }

    init(status: String?) throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, length) == 0 && listen(fd, 4) == 0 && getsockname(fd, $0, &length) == 0
            }
        }
        guard bound else { throw POSIXError(.EADDRNOTAVAIL) }
        self.fd = fd
        self.port = Int(in_port_t(bigEndian: address.sin_port))
        let received = self.received
        Thread.detachNewThread {
            while true {
                let client = accept(fd, nil, nil)
                guard client >= 0 else { return }
                let index = received.withLock { $0.append([]); return $0.count - 1 }
                Thread.detachNewThread {
                    var buffer = [UInt8](repeating: 0, count: 4096)
                    while true {
                        let count = read(client, &buffer, buffer.count)
                        guard count > 0 else { break }
                        let line = String(decoding: buffer[..<count], as: UTF8.self).components(separatedBy: "\r\n")[0]
                        let isFirst = received.withLock { $0[index].append(line); return $0[index].count == 1 }
                        if isFirst, let status {
                            let reply = Array("HTTP/1.1 \(status)\r\nContent-Length: 0\r\n\r\n".utf8)
                            _ = write(client, reply, reply.count)
                        }
                    }
                    close(client)
                }
            }
        }
    }

    deinit { close(fd) }
}
