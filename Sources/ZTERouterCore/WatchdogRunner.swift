import Foundation

public protocol RouterReconnecting: Sendable {
    func reconnectInternet() async throws -> WANConnectionState
}

extension ZTERouterClient: RouterReconnecting {
    public func reconnectInternet() async throws -> WANConnectionState {
        try await reconnectInternet(pauseBetweenDisconnectAndConnect: .milliseconds(300))
    }
}

public enum WatchdogEvaluator {
    public static func weightTally(outcomes: [EndpointProbeOutcome]) -> (reachable: Int, total: Int) {
        let total = outcomes.reduce(0) { $0 + $1.weight }
        let reachable = outcomes.filter(\.reachable).reduce(0) { $0 + $1.weight }
        return (reachable, total)
    }

    public static func isHealthy(outcomes: [EndpointProbeOutcome], policy: WatchdogTriggerPolicy) -> Bool {
        guard !outcomes.isEmpty else { return false }
        switch policy {
        case .weighted:
            let tally = weightTally(outcomes: outcomes)
            return tally.reachable * 2 > tally.total
        case .allUnreachable:
            return outcomes.contains(where: \.reachable)
        case .anyUnreachable:
            return outcomes.allSatisfy(\.reachable)
        }
    }

    public static func formatProbeSummary(_ outcome: EndpointProbeOutcome) -> String {
        let weightTag = outcome.weight > 1 ? " (权重\(outcome.weight))" : ""
        if outcome.reachable {
            let codeText = outcome.statusCode.map { "HTTP \($0)" } ?? "OK"
            return "可达  \(outcome.name)\(weightTag)  \(outcome.elapsedMs)ms  \(codeText)"
        } else {
            let errText = outcome.errorMessage.map { " [\($0)]" } ?? ""
            let codeText = outcome.statusCode.map { " HTTP \($0)" } ?? ""
            return "不可达  \(outcome.name)\(weightTag)  \(outcome.elapsedMs)ms\(codeText)\(errText)"
        }
    }
}

extension WatchdogEvaluator {
    /// Per-endpoint lines for the endpoints probed this round, followed by the verdict over `snapshot`.
    public static func roundLogEntries(
        probed: [EndpointProbeOutcome],
        snapshot: [EndpointProbeOutcome],
        policy: WatchdogTriggerPolicy,
        healthy: Bool,
        verdictLabel: String
    ) -> [WatchdogLogEntry] {
        var entries = probed.map {
            WatchdogLogEntry(level: $0.reachable ? .info : .warning, message: "  \(formatProbeSummary($0))")
        }
        let verdict: String
        if policy == .weighted {
            let tally = weightTally(outcomes: snapshot)
            verdict = (healthy ? "默认代理畅通" : "未达到权重阈值") + "（可达权重 \(tally.reachable)/\(tally.total)）"
        } else {
            verdict = healthy ? "默认代理畅通" : "默认代理不通"
        }
        entries.append(WatchdogLogEntry(level: healthy ? .success : .warning, message: "==> \(verdictLabel)：\(verdict)"))
        return entries
    }

    /// The issue on this Mac's side when every failure of the round has one, i.e. nothing points at the WAN link.
    public static func localIssue(behind outcomes: [EndpointProbeOutcome]) -> ProbeLocalIssue? {
        let failures = outcomes.filter { !$0.reachable }
        return failures.allSatisfy { $0.localIssue != nil } ? failures.first?.localIssue : nil
    }
}

public struct WatchdogRunner: Sendable {
    /// Pause after a successful reconnect before the first verification probe.
    public static let settleSec = 3
    /// After start (or the local network or Bettbox coming back) failures are only logged, never confirmed, for this long.
    public static let warmupSec = 15
    /// Healthy monitoring rounds in a row are logged at most this often; every other round is always logged.
    public static let healthyLogIntervalSec = 60
    /// Pauses after consecutive failed reconnect API calls; the last value repeats.
    public static let apiFailureBackoffSec = [15, 30, 60]

    private let sleep: @Sendable (Duration) async throws -> Void

    public init(
        sleep: @escaping @Sendable (Duration) async throws -> Void = {
            try await Task.sleep(for: $0, clock: .suspending)
        }
    ) {
        self.sleep = sleep
    }

    public func probeAll(
        endpoints: [WatchdogEndpoint],
        prober: any EndpointProbing
    ) async -> [EndpointProbeOutcome] {
        await withTaskGroup(of: (Int, EndpointProbeOutcome).self) { group in
            for (idx, endpoint) in endpoints.enumerated() {
                group.addTask {
                    let result = await prober.check(endpoint)
                    return (idx, result)
                }
            }
            var indexed: [(Int, EndpointProbeOutcome)] = []
            for await item in group {
                indexed.append(item)
            }
            return indexed.sorted(by: { $0.0 < $1.0 }).map(\.1)
        }
    }

    /// Monitoring -> confirming (sustained failure window) -> reconnecting -> verifying -> monitoring.
    /// Any failing endpoint starts the confirmation window, and a reconnect needs `failureWindowSec` of
    /// uninterrupted failure. After a reconnect the link is re-probed (first after `settleSec`, then every
    /// `recheckIntervalSec`) until a healthy round; only after `postReconnectGraceSec` with at least two full
    /// failing rounds does it redial again, and `maxConsecutiveReconnects` unverified reconnects end in a cooldown.
    /// Rounds where every failure is on this Mac's side (no network, Bettbox not running) pause judging until it is fixed.
    /// With `startInVerification` the run begins in verification, taking over right after a manual reconnect.
    public func run(
        config rawConfig: WatchdogConfig,
        prober: any EndpointProbing,
        router: any RouterReconnecting,
        canReconnect: (@Sendable () async -> String?)? = nil,
        startInVerification: Bool = false,
        onEvent: @escaping @Sendable (WatchdogEvent) async -> Void
    ) async {
        let config = rawConfig.clamped()
        let endpoints = config.enabledValidEndpoints
        guard !endpoints.isEmpty else {
            await onEvent(.log(WatchdogLogEntry(level: .warning, message: "未配置有效探测端点，守护无法启动")))
            await onEvent(.phaseChanged(.idle))
            return
        }

        let summaryDesc = endpoints.map { "\($0.displayTitle)(\($0.intervalSec)s/\($0.timeoutSec)s)" }.joined(separator: "、")
        await onEvent(.log(WatchdogLogEntry(
            level: .info,
            message: config.autoReconnectEnabled
                ? "保活守护启动：\(summaryDesc)，持续异常 \(config.failureWindowSec)s 才重连（确认期每 \(config.recheckIntervalSec)s 复检），重连后验证时限 \(config.postReconnectGraceSec)s"
                : "保活守护启动：\(summaryDesc)，自动重连未开启，连续 2 次探测不通仅通知"
        )))

        let session = WatchdogSession(
            runner: self,
            sleep: sleep,
            config: config,
            endpoints: endpoints,
            prober: prober,
            router: router,
            canReconnect: canReconnect,
            onEvent: onEvent
        )
        await session.run(startInVerification: startInVerification)

        await onEvent(.phaseChanged(.idle))
        await onEvent(.log(WatchdogLogEntry(level: .info, message: "保活守护已停止")))
    }
}

/// Mutable state of a single `WatchdogRunner.run`; created and used only by that task.
private final class WatchdogSession {
    private enum Step {
        case monitor
        case redial(reason: String)
        case verify
    }

    private enum VerificationResult {
        case recovered(elapsedSec: Int)
        case stillFailing(elapsedSec: Int)
        case localIssue(ProbeLocalIssue)
    }

    private let runner: WatchdogRunner
    private let sleep: @Sendable (Duration) async throws -> Void
    private let config: WatchdogConfig
    private let endpoints: [WatchdogEndpoint]
    private let prober: any EndpointProbing
    private let router: any RouterReconnecting
    private let canReconnect: (@Sendable () async -> String?)?
    private let onEvent: @Sendable (WatchdogEvent) async -> Void
    private let minIntervalSec: Int
    private let maxTimeoutSec: Int

    private var consecutiveReconnects = 0
    private var apiFailureStreak = 0
    private var notifiedThisOutage = false
    private var latestByID: [UUID: EndpointProbeOutcome] = [:]
    private var nextDueSec: [UUID: Int]
    /// Simulated clock: sleep seconds only (probe time is added to window/verification counters separately).
    private var timelineSec = 0
    /// Probe time spent, in milliseconds (clamped per round like `probeSeconds`); with `timelineSec` it
    /// approximates wall time, so the warm-up is not stretched by slow probes.
    private var probeElapsedMs = 0
    private var warmupUntilMs = 0
    private var nextHealthyLogMs = 0

    private var elapsedEstimateMs: Int { timelineSec * 1000 + probeElapsedMs }

    init(
        runner: WatchdogRunner,
        sleep: @escaping @Sendable (Duration) async throws -> Void,
        config: WatchdogConfig,
        endpoints: [WatchdogEndpoint],
        prober: any EndpointProbing,
        router: any RouterReconnecting,
        canReconnect: (@Sendable () async -> String?)?,
        onEvent: @escaping @Sendable (WatchdogEvent) async -> Void
    ) {
        self.runner = runner
        self.sleep = sleep
        self.config = config
        self.endpoints = endpoints
        self.prober = prober
        self.router = router
        self.canReconnect = canReconnect
        self.onEvent = onEvent
        self.minIntervalSec = endpoints.map(\.intervalSec).min() ?? 15
        self.maxTimeoutSec = max(1, endpoints.map(\.timeoutSec).max() ?? 10)
        self.nextDueSec = Dictionary(uniqueKeysWithValues: endpoints.map { ($0.id, 0) })
    }

    func run(startInVerification: Bool) async {
        var step: Step
        if startInVerification {
            await log(.info, "以重连后验证模式启动（手动重连接管）")
            // The manual reconnect counts as the first attempt if verification fails.
            consecutiveReconnects = 1
            step = .verify
        } else {
            await onEvent(.phaseChanged(.monitoring))
            await beginWarmup()
            step = .monitor
        }

        do {
            while true {
                try Task.checkCancellation()
                switch step {
                case .monitor:
                    step = try await monitorUntilRedial()
                case let .redial(reason):
                    step = try await redial(reason: reason)
                case .verify:
                    step = try await verifyReconnect()
                }
            }
        } catch {
            // Cancellation (or a failing injected sleep) ends the watchdog.
        }
    }

    // MARK: - Monitoring and confirmation

    /// Probes due endpoints on their own intervals; any failing endpoint (outside warm-up) starts confirmation.
    private func monitorUntilRedial() async throws -> Step {
        while true {
            try Task.checkCancellation()
            let dueEndpoints = endpoints.filter { (nextDueSec[$0.id] ?? 0) <= timelineSec }
            guard !dueEndpoints.isEmpty else {
                try await sleepUntilNextDue()
                continue
            }
            let batch = await probe(dueEndpoints)
            let snapshot = endpoints.compactMap { latestByID[$0.id] }
            let healthy = WatchdogEvaluator.isHealthy(outcomes: snapshot, policy: config.triggerPolicy)
            let allReachable = batch.allSatisfy(\.reachable)
            await logRound(snapshot: snapshot, probed: batch, healthy: healthy, verdictLabel: "本轮判定", throttled: allReachable)

            if allReachable {
                consecutiveReconnects = 0
                notifiedThisOutage = false
                await onEvent(.phaseChanged(.monitoring))
                continue
            }
            if let issue = WatchdogEvaluator.localIssue(behind: batch) {
                try await waitForLocalRecovery(from: issue)
                continue
            }
            if elapsedEstimateMs < warmupUntilMs {
                continue
            }
            if let next = try await confirmOutage() {
                return next
            }
        }
    }

    /// Re-probes every endpoint each `recheckIntervalSec`; one healthy round cancels the reconnect.
    /// Returns the next step, or nil to resume monitoring.
    private func confirmOutage() async throws -> Step? {
        await log(
            .warning,
            "探测异常，进入确认期：每 \(config.recheckIntervalSec)s 复检，"
                + (config.autoReconnectEnabled ? "持续异常满 \(config.failureWindowSec)s 才重连" : "自动重连未开启，仅通知")
        )
        var failingSec = 0
        while failingSec < config.failureWindowSec {
            await onEvent(.phaseChanged(.confirming(elapsedSec: failingSec, windowSec: config.failureWindowSec)))
            try await sleepSeconds(config.recheckIntervalSec)

            let recheck = await probe(endpoints)
            let recovered = WatchdogEvaluator.isHealthy(outcomes: recheck, policy: config.triggerPolicy)
            await logRound(snapshot: recheck, probed: recheck, healthy: recovered, verdictLabel: "本轮判定")
            if recovered {
                consecutiveReconnects = 0
                notifiedThisOutage = false
                await log(.success, "确认期内恢复通畅，判定为瞬时抖动，不重连")
                await onEvent(.phaseChanged(.monitoring))
                return nil
            }
            if let issue = WatchdogEvaluator.localIssue(behind: recheck) {
                try await waitForLocalRecovery(from: issue)
                return nil
            }
            if !notifiedThisOutage {
                notifiedThisOutage = true
                await onEvent(.probeFailureDetected(reason: "默认代理连续 2 次探测不通"))
            }
            failingSec += config.recheckIntervalSec + probeSeconds(recheck)
        }

        guard config.autoReconnectEnabled else {
            await onEvent(.phaseChanged(.paused(reason: "默认代理持续不通，自动重连未开启")))
            await log(.warning, "默认代理持续 \(failingSec)s 不通；自动重连未开启，仅通知，继续监测")
            try await pauseAndRescheduleAll(seconds: minIntervalSec)
            return nil
        }
        return .redial(reason: "默认代理持续 \(failingSec)s 不通")
    }

    // MARK: - Reconnecting

    private func redial(reason triggerReason: String) async throws -> Step {
        if let pauseReason = await canReconnect?() {
            await onEvent(.phaseChanged(.paused(reason: pauseReason)))
            await log(.warning, "暂停重连：\(pauseReason)")
            try await pauseAndRescheduleAll(seconds: minIntervalSec)
            return .monitor
        }

        await onEvent(.phaseChanged(.reconnecting))
        await onEvent(.autoReconnectTriggered(reason: triggerReason))
        await log(.warning, "\(triggerReason)，正在触发路由器外网重连…")
        try Task.checkCancellation()

        do {
            let newState = try await router.reconnectInternet()
            await onEvent(.autoReconnectFinished(state: newState))
            if !newState.isConnected {
                await log(.warning, "重连指令已执行，但状态尚未确认在线（\(newState.localizedLabel)）")
            }
            consecutiveReconnects += 1
            apiFailureStreak = 0
            return .verify
        } catch let routerError as ZTERouterError where Self.blocksRetry(routerError) {
            // Retrying cannot help until the user fixes the session or credentials.
            let reason = routerError.logSafeDescription
            await onEvent(.phaseChanged(.paused(reason: reason)))
            await onEvent(.autoReconnectFailed(reason: reason))
            await log(.error, "无法执行重连：\(reason)")
            try await pauseAndRescheduleAll(seconds: max(minIntervalSec, 20))
            return .monitor
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            let reason = (error as? ZTERouterError)?.logSafeDescription ?? error.localizedDescription
            await onEvent(.autoReconnectFailed(reason: reason))
            await log(.error, (error is ZTERouterError ? "路由器重连异常：" : "重连异常：") + reason)
            // The command may have reached the router before the reply was lost, so the attempt still counts.
            consecutiveReconnects += 1
            if consecutiveReconnects >= config.maxConsecutiveReconnects {
                try await coolDown()
                return .monitor
            }
            let backoffTable = WatchdogRunner.apiFailureBackoffSec
            let backoffSec = backoffTable[min(apiFailureStreak, backoffTable.count - 1)]
            apiFailureStreak += 1
            await onEvent(.phaseChanged(.paused(reason: "路由器暂时无法访问，\(backoffSec)s 后重试")))
            await log(.warning, "路由器暂时无法访问，\(backoffSec)s 后重新全量探测")
            try await pauseAndRescheduleAll(seconds: backoffSec)
            latestByID.removeAll()
            await onEvent(.phaseChanged(.monitoring))
            return .monitor
        }
    }

    private static func blocksRetry(_ error: ZTERouterError) -> Bool {
        switch error {
        case .duplicateUser, .wrongPassword, .loginRateLimited, .missingPassword, .sessionExpired:
            return true
        default:
            return false
        }
    }

    // MARK: - Post-reconnect verification

    private func verifyReconnect() async throws -> Step {
        switch try await runVerification() {
        case let .recovered(elapsedSec):
            consecutiveReconnects = 0
            notifiedThisOutage = false
            apiFailureStreak = 0
            await onEvent(.reconnectVerified(recovered: true, elapsedSec: elapsedSec))
            await log(.success, "重连后验证通过（用时 \(elapsedSec)s）")
            await onEvent(.phaseChanged(.monitoring))
            return .monitor
        case let .localIssue(issue):
            // Abandon this verification: a Mac-side outage says nothing about the new WAN link.
            try await waitForLocalRecovery(from: issue)
            return .monitor
        case let .stillFailing(elapsedSec):
            await onEvent(.reconnectVerified(recovered: false, elapsedSec: elapsedSec))
            await log(.warning, "重连后 \(elapsedSec)s 仍不通")
            guard config.autoReconnectEnabled else {
                // Only reachable after a manual reconnect: with auto reconnect off, never redial on our own.
                consecutiveReconnects = 0
                if !notifiedThisOutage {
                    notifiedThisOutage = true
                    await onEvent(.probeFailureDetected(reason: "重连后 \(elapsedSec)s 仍不通"))
                }
                await log(.warning, "自动重连未开启，不再重拨，继续监测")
                await onEvent(.phaseChanged(.monitoring))
                return .monitor
            }
            if consecutiveReconnects >= config.maxConsecutiveReconnects {
                try await coolDown()
                return .monitor
            }
            return .redial(reason: "重连后 \(elapsedSec)s 仍不通")
        }
    }

    /// Full re-probes from `settleSec` after the reconnect, then every `recheckIntervalSec`. Fails only once
    /// the verification limit has passed and at least two full rounds were unhealthy; an in-flight round
    /// always completes before the verdict.
    private func runVerification() async throws -> VerificationResult {
        let windowSec = config.postReconnectGraceSec
        await log(
            .info,
            "重连完成，进入重连后验证：\(WatchdogRunner.settleSec)s 后全量探测，之后每 \(config.recheckIntervalSec)s 一轮，"
                + "\(windowSec)s 内恢复即通过"
        )
        var elapsedMs = 0
        var elapsedSec: Int { elapsedMs / 1000 }
        var rounds = 0
        var pauseSec = WatchdogRunner.settleSec
        while true {
            await onEvent(.phaseChanged(.verifying(elapsedSec: elapsedSec, windowSec: windowSec)))
            try await sleepSeconds(pauseSec)
            elapsedMs += pauseSec * 1000
            pauseSec = config.recheckIntervalSec

            let round = await probe(endpoints)
            rounds += 1
            elapsedMs += probeMilliseconds(round)
            let healthy = WatchdogEvaluator.isHealthy(outcomes: round, policy: config.triggerPolicy)
            await logRound(snapshot: round, probed: round, healthy: healthy, verdictLabel: "验证轮")
            if healthy {
                return .recovered(elapsedSec: elapsedSec)
            }
            if let issue = WatchdogEvaluator.localIssue(behind: round) {
                return .localIssue(issue)
            }
            if elapsedSec >= windowSec && rounds >= 2 {
                return .stillFailing(elapsedSec: elapsedSec)
            }
        }
    }

    private func coolDown() async throws {
        let cooldownSec = config.cooldownSec
        await onEvent(.phaseChanged(.coolingDown(seconds: cooldownSec)))
        await log(.error, "已连续重连 \(consecutiveReconnects) 次且期间未见恢复，冷却 \(cooldownSec)s 后再继续监测")
        consecutiveReconnects = 0
        try await pauseAndRescheduleAll(seconds: cooldownSec)
        latestByID.removeAll()
        await onEvent(.phaseChanged(.monitoring))
    }

    // MARK: - Local network and warm-up

    /// Holds all judging (no notification, no redial, no reconnect counting) while every failure of a
    /// full round is on this Mac's side, then warms up before monitoring resumes.
    private func waitForLocalRecovery(from initialIssue: ProbeLocalIssue) async throws {
        var issue = initialIssue
        await log(.warning, "\(issue.displayName)，暂停判定")
        while true {
            await onEvent(.phaseChanged(.paused(reason: "\(issue.displayName)，等待恢复")))
            try await sleepSeconds(config.recheckIntervalSec)
            let round = await probe(endpoints)
            let healthy = WatchdogEvaluator.isHealthy(outcomes: round, policy: config.triggerPolicy)
            if let current = WatchdogEvaluator.localIssue(behind: round) {
                issue = current
                // Keep the UI current without flooding the log while the Mac is offline.
                await onEvent(.probeRoundCompleted(round, overallHealthy: healthy))
                continue
            }
            await logRound(snapshot: round, probed: round, healthy: healthy, verdictLabel: "本轮判定")
            if healthy {
                // The outage behind any earlier redial is over; a later one starts from scratch.
                consecutiveReconnects = 0
                notifiedThisOutage = false
                apiFailureStreak = 0
            }
            break
        }
        await log(.info, issue.recoveredText)
        await onEvent(.phaseChanged(.monitoring))
        await beginWarmup()
    }

    private func beginWarmup() async {
        warmupUntilMs = elapsedEstimateMs + WatchdogRunner.warmupSec * 1000
        await log(.info, "暖机 \(WatchdogRunner.warmupSec)s：期间探测失败只记录，不进入确认期")
    }

    // MARK: - Helpers

    /// Probes `targets`, records them in the snapshot and reschedules each on its own interval.
    private func probe(_ targets: [WatchdogEndpoint]) async -> [EndpointProbeOutcome] {
        let outcomes = await runner.probeAll(endpoints: targets, prober: prober)
        probeElapsedMs += probeMilliseconds(outcomes)
        for outcome in outcomes { latestByID[outcome.id] = outcome }
        for ep in targets { nextDueSec[ep.id] = timelineSec + ep.intervalSec }
        return outcomes
    }

    /// A round lasts its pause plus its slowest probe, clamped to the max endpoint timeout so any
    /// cross-sleep socket stall can never inflate a single round across a whole window.
    private func probeSeconds(_ outcomes: [EndpointProbeOutcome]) -> Int {
        probeMilliseconds(outcomes) / 1000
    }

    private func probeMilliseconds(_ outcomes: [EndpointProbeOutcome]) -> Int {
        min(max(0, outcomes.map(\.elapsedMs).max() ?? 0), maxTimeoutSec * 1000)
    }

    private func sleepSeconds(_ seconds: Int) async throws {
        try await sleep(.seconds(seconds))
        timelineSec += seconds
    }

    /// Sleeps, then makes every endpoint due so the next monitoring round is a full fresh probe.
    private func pauseAndRescheduleAll(seconds: Int) async throws {
        if seconds > 0 {
            try await sleep(.seconds(seconds))
        }
        timelineSec += seconds
        for ep in endpoints { nextDueSec[ep.id] = timelineSec }
    }

    private func sleepUntilNextDue() async throws {
        let earliest = endpoints.compactMap { nextDueSec[$0.id] }.min() ?? (timelineSec + 5)
        let delta = max(1, earliest - timelineSec)
        try await sleep(.seconds(delta))
        timelineSec = max(earliest, timelineSec + delta)
    }

    private func logRound(
        snapshot: [EndpointProbeOutcome],
        probed: [EndpointProbeOutcome],
        healthy: Bool,
        verdictLabel: String,
        throttled: Bool = false
    ) async {
        await onEvent(.probeRoundCompleted(snapshot, overallHealthy: healthy))
        if throttled {
            guard elapsedEstimateMs >= nextHealthyLogMs else { return }
            nextHealthyLogMs = elapsedEstimateMs + WatchdogRunner.healthyLogIntervalSec * 1000
        } else {
            nextHealthyLogMs = 0
        }
        for entry in WatchdogEvaluator.roundLogEntries(
            probed: probed, snapshot: snapshot, policy: config.triggerPolicy, healthy: healthy, verdictLabel: verdictLabel
        ) {
            await onEvent(.log(entry))
        }
    }

    private func log(_ level: WatchdogLogLevel, _ message: String) async {
        await onEvent(.log(WatchdogLogEntry(level: level, message: message)))
    }
}
