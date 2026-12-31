import AppKit
import SwiftUI
import UserNotifications
import ZTERouterCore

struct WatchdogView: View {
    @Bindable var viewModel: RouterViewModel

    @State private var draftConfig: WatchdogConfig = WatchdogConfig()
    @State private var hasUnappliedEdits: Bool = false

    private static let logTimeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    private static let reconnectTimeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm:ss"
        return f
    }()

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                controlHeaderCard
                endpointsCard
                policyAndTimingCard
                reconnectLogCard
                logCard
            }
            .padding(16)
        }
        .onAppear {
            draftConfig = viewModel.settings.watchdogConfig
            hasUnappliedEdits = false
            Task { await viewModel.notifier.refreshAuthorizationStatus() }
        }
    }

    // MARK: - Control Header

    private var controlHeaderCard: some View {
        GroupBox {
            HStack(spacing: 12) {
                Circle()
                    .fill(phaseColor)
                    .frame(width: 10, height: 10)

                VStack(alignment: .leading, spacing: 2) {
                    Text("Bettbox 默认代理保活守护")
                        .font(.headline)
                    Text(viewModel.watchdogPhase.displayLabel)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                if hasUnappliedEdits {
                    Button("保存并应用改动") {
                        applyDraftConfig()
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.orange)
                }

                Button {
                    if hasUnappliedEdits {
                        applyDraftConfig()
                    }
                    Task { await viewModel.runSingleWatchdogProbe() }
                } label: {
                    if viewModel.isProbingOnce {
                        ProgressView().controlSize(.small)
                    } else {
                        Label("立即探测一次", systemImage: "stethoscope")
                    }
                }
                .disabled(viewModel.isProbingOnce)

                Button {
                    if hasUnappliedEdits {
                        applyDraftConfig()
                    }
                    viewModel.toggleWatchdog()
                } label: {
                    Label(
                        viewModel.isWatchdogRunning ? "停止守护" : "启动守护",
                        systemImage: viewModel.isWatchdogRunning ? "stop.fill" : "play.fill"
                    )
                }
                .buttonStyle(.borderedProminent)
                .tint(viewModel.isWatchdogRunning ? .red : .green)
            }
            .padding(6)
        }
    }

    // MARK: - Editable Endpoints

    private var endpointsCard: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("探测端点列表（支持手动编辑域名、权重与独立频率/超时）")
                        .font(.subheadline.weight(.semibold))
                        .help("所有探测都经本机 Bettbox（127.0.0.1:\(String(URLEndpointProber.bettboxProxyPort))）发出，请只填分流规则指向「默认代理」的域名")
                    Spacer()
                    Button {
                        draftConfig.endpoints.append(WatchdogEndpoint(name: "自定义站点", urlString: "https://"))
                        markDirty()
                    } label: {
                        Label("新增端点", systemImage: "plus")
                    }
                    .controlSize(.small)

                    Button("恢复默认预设") {
                        draftConfig.endpoints = WatchdogEndpoint.defaultPresets
                        applyDraftConfig()
                    }
                    .controlSize(.small)
                }

                if draftConfig.endpoints.isEmpty {
                    Text("暂无探测端点，请点击「新增端点」或「恢复默认预设」。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.vertical, 8)
                } else {
                    VStack(spacing: 8) {
                        ForEach($draftConfig.endpoints) { $ep in
                            endpointRow(endpoint: $ep)
                        }
                    }
                }
            }
            .padding(6)
        }
    }

    private func endpointRow(endpoint: Binding<WatchdogEndpoint>) -> some View {
        let epVal = endpoint.wrappedValue
        let outcome = viewModel.lastProbeOutcomes.first(where: { $0.id == epVal.id })

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Toggle("", isOn: endpoint.isEnabled)
                    .labelsHidden()
                    .onChange(of: epVal.isEnabled) { _, _ in applyDraftConfig() }

                TextField("名称", text: endpoint.name, prompt: Text("名称"))
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 112)
                    .onChange(of: epVal.name) { _, _ in markDirty() }
                    .onSubmit { applyDraftConfig() }

                TextField("检测链接 (http/https)", text: endpoint.urlString, prompt: Text("http://cp.cloudflare.com/generate_204"))
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.body, design: .monospaced))
                    .onChange(of: epVal.urlString) { _, _ in markDirty() }
                    .onSubmit { applyDraftConfig() }

                Picker("", selection: endpoint.weight) {
                    ForEach(Array(WatchdogEndpoint.weightRange), id: \.self) { w in
                        Text("权重 \(w)").tag(w)
                    }
                }
                .labelsHidden()
                .frame(width: 78)
                .help("端点权重（1–10）。按权重判定时，可达权重之和须超过总权重 50%")
                .onChange(of: epVal.weight) { _, _ in applyDraftConfig() }

                outcomeBadge(outcome)

                Button(role: .destructive) {
                    draftConfig.endpoints.removeAll { $0.id == epVal.id }
                    applyDraftConfig()
                } label: {
                    Image(systemName: "trash")
                }
                .buttonStyle(.borderless)
                .help("删除此端点")
            }

            HStack(spacing: 18) {
                numberInput("检测频率 (s)", value: endpoint.intervalSec, range: WatchdogEndpoint.intervalRange, fieldWidth: 56)
                numberInput("单次超时 (s)", value: endpoint.timeoutSec, range: WatchdogEndpoint.timeoutRange, fieldWidth: 56)
                Spacer()
            }
            .padding(.leading, 28)
        }
        .padding(8)
        .background(.quaternary.opacity(0.25), in: RoundedRectangle(cornerRadius: 8))
    }

    @ViewBuilder
    private func outcomeBadge(_ outcome: EndpointProbeOutcome?) -> some View {
        if let outcome {
            let tint: Color = outcome.reachable ? .green : .red
            Text(outcome.reachable ? "\(outcome.statusCode.map(String.init) ?? "OK") · \(outcome.elapsedMs)ms" : "不可达")
                .font(.caption2.monospacedDigit().weight(.medium))
                .foregroundStyle(tint)
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .background(tint.opacity(0.14), in: Capsule())
                .frame(minWidth: 82)
                .help(outcome.reachable ? "" : (outcome.errorMessage ?? "探测失败"))
        } else {
            Text("待探测")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .frame(minWidth: 82)
        }
    }

    // MARK: - Policy & Timing

    private var policyAndTimingCard: some View {
        GroupBox("检测策略与防抖参数") {
            VStack(alignment: .leading, spacing: 10) {
                Toggle("打开 App 后自动启动默认代理保活守护", isOn: $draftConfig.autoStart)
                    .onChange(of: draftConfig.autoStart) { _, _ in applyDraftConfig() }

                Toggle("默认代理持续不通时自动重连外网（关闭则仅推送通知）", isOn: $draftConfig.autoReconnectEnabled)
                    .onChange(of: draftConfig.autoReconnectEnabled) { _, _ in applyDraftConfig() }

                Toggle("仅在当前 Wi-Fi 或以太网卡已匹配当前路由器配置时自动重连", isOn: $draftConfig.onlyWhenWiFiMatched)
                    .onChange(of: draftConfig.onlyWhenWiFiMatched) { _, _ in applyDraftConfig() }

                Toggle("探测不通、自动重连与重连前后 IP 变化时推送 macOS 系统通知（含手动重连）", isOn: Bindable(viewModel.settings).systemNotificationsEnabled)

                if viewModel.settings.systemNotificationsEnabled && viewModel.notifier.authorizationStatus == .denied {
                    HStack(spacing: 8) {
                        Image(systemName: "bell.slash.fill")
                            .foregroundStyle(.orange)
                        Text("系统通知权限已被拒绝，请在系统设置中允许 ZTERouterBar 发送通知。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("打开通知设置") {
                            viewModel.notifier.openSystemNotificationSettings()
                        }
                        .controlSize(.small)
                    }
                    .padding(8)
                    .background(Color.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 6))
                }

                Picker("触发重连条件:", selection: $draftConfig.triggerPolicy) {
                    ForEach(WatchdogTriggerPolicy.allCases) { policy in
                        Text(policy.displayName).tag(policy)
                    }
                }
                .frame(maxWidth: 460)
                .onChange(of: draftConfig.triggerPolicy) { _, _ in applyDraftConfig() }

                Grid(alignment: .leading, horizontalSpacing: 20, verticalSpacing: 8) {
                    GridRow {
                        numberInput("持续异常多久才重连 (s)", value: $draftConfig.failureWindowSec, range: WatchdogConfig.failureWindowRange)
                        numberInput("确认期复检间隔 (s)", value: $draftConfig.recheckIntervalSec, range: WatchdogConfig.recheckIntervalRange)
                    }
                    GridRow {
                        numberInput("重连后验证时限 (s)", value: $draftConfig.postReconnectGraceSec, range: WatchdogConfig.postReconnectGraceRange)
                        numberInput("连续重连上限 (次)", value: $draftConfig.maxConsecutiveReconnects, range: WatchdogConfig.maxConsecutiveReconnectsRange)
                    }
                    GridRow {
                        numberInput("触发上限后冷却 (s)", value: $draftConfig.cooldownSec, range: WatchdogConfig.cooldownRange)
                    }
                }

                Text("触发节奏：各端点按自身频率(s)与超时(s)经本机 Bettbox 独立检测，每次新建连接；本轮探测按上方策略判定不通才进入确认期，每 \(draftConfig.recheckIntervalSec)s 对全部端点复检，连续 2 次不通先推送通知，任一轮恢复即取消；本机网络断开或 Bettbox 未运行时只暂停判定。"
                    + (draftConfig.autoReconnectEnabled
                        ? "持续异常满 \(draftConfig.failureWindowSec)s 才重连；重连（含手动重连）后 \(WatchdogRunner.settleSec)s 开始验证，每 \(draftConfig.recheckIntervalSec)s 一轮，任一轮正常即通过，\(draftConfig.postReconnectGraceSec)s 内仍不通则再次重连，连续 \(draftConfig.maxConsecutiveReconnects) 次未通过则冷却 \(draftConfig.cooldownSec)s。"
                        : "自动重连未开启：只通知、不重连，下方重连参数暂不生效。"))
                    .font(.caption)
                    .foregroundStyle(.secondary)

                HStack {
                    Button("恢复默认参数") {
                        draftConfig = draftConfig.withDefaultParameters()
                        applyDraftConfig()
                    }
                    .controlSize(.small)

                    Spacer()
                    Button("保存并应用参数") {
                        applyDraftConfig()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!hasUnappliedEdits)
                }
            }
            .padding(6)
        }
    }

    /// `fieldWidth` is set for the compact per-endpoint inputs; the default lays out the aligned parameter grid.
    private func numberInput(_ label: String, value: Binding<Int>, range: ClosedRange<Int>, fieldWidth: CGFloat? = nil) -> some View {
        HStack(spacing: fieldWidth == nil ? 8 : 6) {
            Text(label + ":")
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: fieldWidth == nil ? 168 : nil, alignment: .leading)
            TextField("", value: value, format: .number)
                .textFieldStyle(.roundedBorder)
                .frame(width: fieldWidth ?? 72)
                .onChange(of: value.wrappedValue) { _, _ in markDirty() }
                .onSubmit { applyDraftConfig() }
            Stepper("", value: value, in: range)
                .labelsHidden()
                .onChange(of: value.wrappedValue) { _, _ in markDirty() }
        }
    }

    // MARK: - Live Log

    private var reconnectLogCard: some View {
        logListCard(
            title: "重连记录",
            entries: viewModel.reconnectLogs,
            emptyText: "暂无重连记录。自动与手动重连的触发原因、结果与 IP 变化会记录在这里。",
            timeFormatter: Self.reconnectTimeFormatter,
            height: 120
        ) { EmptyView() }
    }

    private var logCard: some View {
        logListCard(
            title: "保活运行日志",
            entries: viewModel.watchdogLogs,
            emptyText: "暂无日志。点击「启动守护」或「立即探测一次」开始监测。",
            timeFormatter: Self.logTimeFormatter,
            height: 200
        ) {
            Button("清空") {
                viewModel.clearWatchdogLogs()
            }
            .controlSize(.small)
            .disabled(viewModel.watchdogLogs.isEmpty)
        }
    }

    private func logListCard(
        title: String,
        entries: [WatchdogLogEntry],
        emptyText: String,
        timeFormatter: DateFormatter,
        height: CGFloat,
        @ViewBuilder extraButtons: () -> some View
    ) -> some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("\(title) (\(entries.count))")
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                    Button("打开日志目录") {
                        try? FileManager.default.createDirectory(at: RouterViewModel.logDirectory, withIntermediateDirectories: true)
                        NSWorkspace.shared.open(RouterViewModel.logDirectory)
                    }
                    .controlSize(.small)
                    .help("运行日志按天存档并只保留最近 3 天；重连记录单独保存在 reconnect.log")

                    Button("复制") {
                        let text = entries.map {
                            "\(timeFormatter.string(from: $0.timestamp))  \($0.message)"
                        }.joined(separator: "\n")
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(text, forType: .string)
                        viewModel.showToast("已复制\(title)")
                    }
                    .controlSize(.small)
                    .disabled(entries.isEmpty)

                    extraButtons()
                }

                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 3) {
                            if entries.isEmpty {
                                Text(emptyText)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .padding(8)
                            } else {
                                ForEach(entries) { entry in
                                    HStack(alignment: .top, spacing: 8) {
                                        Text(timeFormatter.string(from: entry.timestamp))
                                            .font(.system(.caption2, design: .monospaced))
                                            .foregroundStyle(.secondary)
                                        Text(entry.message)
                                            .font(.system(.caption, design: .monospaced))
                                            .foregroundStyle(colorForLevel(entry.level))
                                            .textSelection(.enabled)
                                    }
                                    .id(entry.id)
                                }
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(8)
                    }
                    .frame(height: height)
                    .background(Color(nsColor: .textBackgroundColor).opacity(0.65), in: RoundedRectangle(cornerRadius: 8))
                    .onChange(of: entries.last?.id, initial: true) { _, lastID in
                        if let lastID {
                            proxy.scrollTo(lastID, anchor: .bottom)
                        }
                    }
                }
            }
            .padding(6)
        }
    }

    // MARK: - Helpers

    private var phaseColor: Color {
        switch viewModel.watchdogPhase {
        case .idle: .secondary
        case .monitoring: .green
        case .confirming, .verifying: .orange
        case .reconnecting: .blue
        case .coolingDown, .paused: .orange
        }
    }

    private func colorForLevel(_ level: WatchdogLogLevel) -> Color {
        switch level {
        case .info: .primary
        case .success: .green
        case .warning: .orange
        case .error: .red
        }
    }

    private func markDirty() {
        hasUnappliedEdits = (draftConfig.clamped() != viewModel.settings.watchdogConfig)
    }

    private func applyDraftConfig() {
        draftConfig = draftConfig.clamped()
        viewModel.updateWatchdogConfig(draftConfig)
        hasUnappliedEdits = false
    }
}
