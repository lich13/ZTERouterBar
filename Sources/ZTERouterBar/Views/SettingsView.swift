import SwiftUI
import ZTERouterCore

struct SettingsView: View {
    @Bindable var viewModel: RouterViewModel

    @State private var editingProfileID: UUID?
    @State private var nameDraft: String = ""
    @State private var urlDraft: String = ""
    @State private var passwordDraft: String = ""
    @State private var wifiSSIDsDraft: String = ""
    @State private var hashDraft: AuthHashPreference = .auto
    @State private var wiredDraft: [WiredInterfaceIdentity] = []
    @State private var savedNote: String?
    @State private var editingHasStoredPassword: Bool = false
    @State private var editingCredentialIssue: ProfileCredentialIssue?

    var body: some View {
        Form {
            wifiRecognitionSection
            profilesListSection
            profileEditorSection
            generalPreferencesSection
        }
        .formStyle(.grouped)
        .padding(8)
        .onAppear {
            loadProfileIntoEditor(viewModel.activeProfile)
        }
        .onChange(of: viewModel.settings.activeProfileID) { _, newID in
            if let profile = viewModel.settings.profiles.first(where: { $0.id == newID }) {
                loadProfileIntoEditor(profile)
            }
        }
    }

    // MARK: - Wi-Fi Recognition Section

    private var wifiRecognitionSection: some View {
        Section("Wi-Fi / 以太网卡自动识别") {
            HStack(spacing: 10) {
                Image(systemName: viewModel.wifiMonitor.isLocationAuthorized ? "wifi" : "location.slash")
                    .foregroundStyle(viewModel.wifiMonitor.isLocationAuthorized ? .green : .orange)

                VStack(alignment: .leading, spacing: 2) {
                    if let ssid = viewModel.wifiMonitor.currentSSID {
                        Text("当前 Wi-Fi：\(ssid)")
                            .font(.subheadline.weight(.medium))
                        if let matched = viewModel.matchedProfileForCurrentWiFi {
                            Text("已匹配配置：\(matched.name)")
                                .font(.caption)
                                .foregroundStyle(.green)
                        } else {
                            Text("尚未将此 Wi-Fi 绑定到任何路由器配置")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    } else if viewModel.wifiMonitor.isLocationAuthorized {
                        Text("未检测到已连接的 Wi-Fi 名称")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    } else {
                        Text("需要授权定位权限以读取当前 Wi-Fi 名称")
                            .font(.subheadline)
                        Text("macOS 要求授权定位服务才能获取 SSID 用于自动切换配置")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Spacer()

                if !viewModel.wifiMonitor.isLocationAuthorized {
                    if viewModel.wifiMonitor.authorizationStatus == .notDetermined {
                        Button("授权识别 Wi-Fi") {
                            viewModel.wifiMonitor.requestLocationPermission()
                        }
                        .buttonStyle(.borderedProminent)
                    } else {
                        Button("打开系统定位设置") {
                            viewModel.wifiMonitor.openSystemLocationSettings()
                        }
                        .buttonStyle(.bordered)
                    }
                }

                Button("刷新") {
                    viewModel.triggerWiFiAutoMatch()
                }
            }

            ForEach(recognitionWiredInterfaces, id: \.self) { interface in
                HStack(spacing: 10) {
                    Image(systemName: "cable.connector")
                        .foregroundStyle(.green)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("当前以太网卡：\(interface.displayLabel)")
                            .font(.subheadline.weight(.medium))
                        if let bound = viewModel.settings.profiles.first(where: { $0.matches(wired: interface) }) {
                            Text("已匹配配置：\(bound.name)")
                                .font(.caption)
                                .foregroundStyle(.green)
                        } else {
                            Text("尚未将此网卡绑定到任何路由器配置")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                }
            }

            Toggle("切换 Wi-Fi 或以太网卡时自动匹配并切换路由器配置", isOn: Binding(
                get: { viewModel.settings.autoMatchByWiFi },
                set: {
                    viewModel.settings.autoMatchByWiFi = $0
                    if $0 { viewModel.triggerWiFiAutoMatch() }
                }
            ))
        }
    }

    // MARK: - Multi-Profile List

    private var profilesListSection: some View {
        Section {
            ForEach(viewModel.settings.profiles) { profile in
                let isEditing = editingProfileID == profile.id
                let isActive = viewModel.settings.activeProfileID == profile.id
                HStack(spacing: 10) {
                    Image(systemName: isActive ? "checkmark.circle.fill" : "wifi.router")
                        .foregroundStyle(isActive ? .green : .secondary)

                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(profile.name)
                                .font(.subheadline.weight(isActive ? .semibold : .regular))
                            if isActive {
                                Text("当前使用")
                                    .font(.caption2)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(Color.green.opacity(0.15), in: Capsule())
                                    .foregroundStyle(.green)
                            }
                        }
                        Text(profileSummary(profile))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    Spacer()

                    if !isActive {
                        Button("切换使用") {
                            viewModel.selectProfile(profile.id)
                            loadProfileIntoEditor(profile)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }

                    Button(isEditing ? "正在编辑" : "编辑") {
                        loadProfileIntoEditor(profile)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(isEditing)

                    if viewModel.settings.profiles.count > 1 {
                        Button(role: .destructive) {
                            viewModel.deleteProfile(id: profile.id)
                            loadProfileIntoEditor(viewModel.activeProfile)
                        } label: {
                            Image(systemName: "trash")
                        }
                        .buttonStyle(.borderless)
                        .help("删除此配置")
                    }
                }
                .padding(.vertical, 2)
            }
        } header: {
            HStack {
                Text("已保存的路由器配置 (\(viewModel.settings.profiles.count))")
                Spacer()
                Button {
                    let created = viewModel.settings.addNewProfile(suggestedSSID: viewModel.wifiMonitor.currentSSID)
                    loadProfileIntoEditor(created)
                    viewModel.selectProfile(created.id)
                } label: {
                    Label("新增配置", systemImage: "plus")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
    }

    // MARK: - Profile Editor

    private var profileEditorSection: some View {
        Section("编辑配置详情") {
            TextField("配置名称", text: $nameDraft, prompt: Text("例如：随身 5G Wi-Fi / 客厅路由器"))
            TextField("管理后台地址", text: $urlDraft, prompt: Text("http://192.168.8.1"))
            SecureField("管理密码 (按配置独立加密存入钥匙串)", text: $passwordDraft, prompt: Text("输入管理密码"))

            if let targetID = editingProfileID, let issue = editingCredentialIssue {
                HStack(spacing: 8) {
                    Image(systemName: "key.fill")
                        .foregroundStyle(.orange)
                    Text(
                        issue.isSystemDeferred
                            ? "钥匙串读取暂受限（状态码 \(issue.statusCode)），可点击重新读取或直接输入新密码覆盖。"
                            : "上次读取钥匙串凭据未获授权（状态码 \(issue.statusCode)），系统不会自动重复弹窗。"
                    )
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    Spacer()
                    Button("重新读取钥匙串凭据") {
                        let refreshed = viewModel.retryUnlockProfileFromEditor(id: targetID)
                        passwordDraft = refreshed.password
                        editingHasStoredPassword = refreshed.hasStoredPassword
                        editingCredentialIssue = refreshed.issue
                        if refreshed.issue == nil && !refreshed.password.isEmpty {
                            savedNote = "已成功读取钥匙串中的管理密码。"
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }

            HStack {
                TextField("绑定 Wi-Fi 名称 (多个用逗号分隔)", text: $wifiSSIDsDraft, prompt: Text("例如：MyWiFi_5G, MyWiFi_2.4G"))
                Button("填入当前 Wi-Fi") {
                    appendCurrentWiFiToDraft()
                }
                .disabled(viewModel.wifiMonitor.currentSSID == nil)
            }

            wiredBindingEditor

            Picker("AD 签名算法", selection: $hashDraft) {
                ForEach(AuthHashPreference.allCases) { algo in
                    Text(algo.displayName).tag(algo)
                }
            }

            HStack(spacing: 10) {
                Button("保存并测试连接") {
                    Task {
                        guard let targetID = editingProfileID else { return }
                        let updated = RouterProfile(
                            id: targetID,
                            name: nameDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "路由器配置" : nameDraft.trimmingCharacters(in: .whitespacesAndNewlines),
                            routerURLString: urlDraft.trimmingCharacters(in: .whitespacesAndNewlines),
                            wifiSSIDs: RouterProfile.normalizeSSIDList(wifiSSIDsDraft),
                            hashPreference: hashDraft,
                            wiredInterfaces: wiredDraft
                        )
                        savedNote = nil
                        await viewModel.saveProfile(updated, password: passwordDraft, activateAndTest: true)
                        let refreshed = viewModel.editorCredentialSnapshot(forProfileID: targetID)
                        editingHasStoredPassword = refreshed.hasStoredPassword
                        editingCredentialIssue = refreshed.issue
                        if viewModel.lastError == nil {
                            savedNote = "已保存并成功连接「\(updated.name)」。"
                        }
                    }
                }
                .buttonStyle(.borderedProminent)

                if let targetID = editingProfileID, editingHasStoredPassword {
                    Button("清除此配置密码", role: .destructive) {
                        viewModel.clearPassword(forProfileID: targetID)
                        editingHasStoredPassword = false
                        editingCredentialIssue = nil
                        passwordDraft = ""
                        savedNote = "已从钥匙串移除此配置的密码。"
                    }
                }

                if let savedNote {
                    Text(savedNote).font(.caption).foregroundStyle(.green)
                }
            }
        }
    }

    /// Wired interfaces worth showing: those with an IPv4 address, plus any bound one whose link is up.
    private var recognitionWiredInterfaces: [WiredInterfaceIdentity] {
        let monitor = viewModel.wifiMonitor
        let bound = monitor.activeWiredInterfaces.filter { interface in
            viewModel.settings.profiles.contains { $0.matches(wired: interface) }
        }
        let extra = monitor.addressedWiredInterfaces.filter { candidate in
            !bound.contains { $0.sameDevice(as: candidate) }
        }
        return bound + extra
    }

    private var wiredBindingEditor: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("绑定以太网卡")
                Spacer()
                Menu("绑定当前以太网卡") {
                    let candidates = viewModel.wifiMonitor.addressedWiredInterfaces
                    if candidates.isEmpty {
                        Text("当前没有已连接的以太网卡")
                    }
                    ForEach(candidates, id: \.self) { interface in
                        Button(interface.displayLabel) {
                            if !wiredDraft.contains(where: { $0.sameDevice(as: interface) }) {
                                wiredDraft.append(interface)
                            }
                        }
                        .disabled(wiredDraft.contains(where: { $0.sameDevice(as: interface) }))
                    }
                }
                .fixedSize()
            }
            if wiredDraft.isEmpty {
                Text("未绑定。通过 USB 或网线连接此路由器时，可绑定对应网卡：连上该网卡即视为已连接此路由器（用于自动匹配配置与按网络启动）。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(wiredDraft, id: \.self) { interface in
                    HStack(spacing: 6) {
                        Image(systemName: "cable.connector")
                            .foregroundStyle(.secondary)
                        Text(interface.displayLabel)
                        Text(interface.hardwareAddress)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button {
                            wiredDraft.removeAll { $0.sameDevice(as: interface) }
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                        }
                        .buttonStyle(.borderless)
                        .help("解除绑定此网卡（保存后生效）")
                    }
                }
            }
        }
    }

    // MARK: - General Preferences

    private var generalPreferencesSection: some View {
        Section("状态栏与快捷操作") {
            Picker("状态栏显示风格", selection: Binding(
                get: { viewModel.settings.menuBarDisplayStyle },
                set: { viewModel.settings.menuBarDisplayStyle = $0 }
            )) {
                ForEach(MenuBarDisplayStyle.allCases) { style in
                    Text(style.displayName).tag(style)
                }
            }

            Picker("状态轮询间隔", selection: Binding(
                get: { viewModel.settings.pollingInterval },
                set: { viewModel.settings.pollingInterval = $0 }
            )) {
                Text("2 秒").tag(2.0)
                Text("3 秒").tag(3.0)
                Text("5 秒").tag(5.0)
                Text("10 秒").tag(10.0)
            }

            Toggle("启用全局快捷键 ⌃⌥W 一键重连外网", isOn: Binding(
                get: { viewModel.settings.globalShortcutEnabled },
                set: { viewModel.settings.globalShortcutEnabled = $0 }
            ))

            Picker("启动方式", selection: Binding(
                get: { viewModel.launchMode },
                set: { viewModel.setLaunchMode($0) }
            )) {
                ForEach(LaunchMode.allCases) { mode in
                    Text(mode.displayName)
                        .tag(mode)
                        .selectionDisabled(mode == .wifiOnly && !viewModel.canUseWiFiOnlyLaunch)
                }
            }

            Text(viewModel.canUseWiFiOnlyLaunch
                ? "「仅连接已绑定 Wi-Fi 或以太网卡时启动」：平时不常驻；连上任一配置绑定的 Wi-Fi，或插上绑定的以太网卡（如 USB 连接的路由器）时由系统即时拉起；两者都断开后约 1.5 秒自动退出（Wi-Fi 短暂断连留有 8 秒漫游缓冲）。在已绑定网络下手动退出后，需重新连接该 Wi-Fi、重新插拔该网卡或手动打开才会再次启动。"
                : "「仅连接已绑定 Wi-Fi 或以太网卡时启动」需要先为路由器配置绑定以太网卡，或绑定 Wi-Fi 名称并授权定位权限以识别当前 Wi-Fi。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - Helpers

    private func loadProfileIntoEditor(_ profile: RouterProfile) {
        editingProfileID = profile.id
        nameDraft = profile.name
        urlDraft = profile.routerURLString
        wifiSSIDsDraft = profile.wifiSSIDs.joined(separator: ", ")
        hashDraft = profile.hashPreference
        wiredDraft = profile.wiredInterfaces
        let snapshot = viewModel.editorCredentialSnapshot(forProfileID: profile.id)
        passwordDraft = snapshot.password
        editingHasStoredPassword = snapshot.hasStoredPassword
        editingCredentialIssue = snapshot.issue
        savedNote = nil
    }

    private func appendCurrentWiFiToDraft() {
        viewModel.wifiMonitor.refreshSSID()
        guard let ssid = viewModel.wifiMonitor.currentSSID else { return }
        var existing = RouterProfile.normalizeSSIDList(wifiSSIDsDraft)
        if !existing.contains(where: { $0.caseInsensitiveCompare(ssid) == .orderedSame }) {
            existing.append(ssid)
        }
        wifiSSIDsDraft = existing.joined(separator: ", ")
    }

    private func profileSummary(_ profile: RouterProfile) -> String {
        let wifiText = profile.wifiSSIDs.isEmpty ? "未绑定 Wi-Fi" : "Wi-Fi: \(profile.wifiSSIDs.joined(separator: ", "))"
        let wiredText = profile.wiredInterfaces.isEmpty
            ? ""
            : " · 以太网卡: \(profile.wiredInterfaces.map { $0.displayName.isEmpty ? $0.hardwareAddress : $0.displayName }.joined(separator: ", "))"
        return "\(profile.routerURLString) · \(wifiText)\(wiredText)"
    }
}
