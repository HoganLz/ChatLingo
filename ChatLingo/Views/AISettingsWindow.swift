import SwiftUI
import AppKit
import ChatLingoShared

/// Native macOS Settings window for ChatLingo V1.0 multi-provider AI translation management,
/// strategy controls, privacy disclosure, and live provider health monitoring.
@MainActor
public final class AISettingsWindowController {
    private var window: NSWindow?

    public init() {}

    public func show(viewModel: AppViewModel) {
        if let existing = window {
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let contentView = AISettingsView(viewModel: viewModel)
        let hosting = NSHostingView(rootView: contentView)
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 680, height: 560),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        win.title = "ChatLingo \(UpdateChecker.displayVersion) — AI 多引擎翻译设置"
        win.minSize = NSSize(width: 620, height: 500)
        win.contentView = hosting
        win.center()
        win.isReleasedWhenClosed = false
        self.window = win
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
}

public struct AISettingsView: View {
    @ObservedObject var viewModel: AppViewModel
    @State private var selectedTab: Int = 0
    @State private var selectedProvider: ProviderIdentifier = .openai

    public init(viewModel: AppViewModel) {
        self.viewModel = viewModel
    }

    public var body: some View {
        TabView(selection: $selectedTab) {
            providerManagementTab
                .tabItem {
                    Label("Provider 管理", systemImage: "cpu")
                }
                .tag(0)

            translationPolicyTab
                .tabItem {
                    Label("翻译与隐私设置", systemImage: "slider.horizontal.3")
                }
                .tag(1)

            statusMonitorTab
                .tabItem {
                    Label("状态监控", systemImage: "waveform.path.ecg")
                }
                .tag(2)
        }
        .padding(14)
        .frame(minWidth: 640, minHeight: 520)
        .onAppear {
            viewModel.refreshRuntimeStatus()
        }
    }

    // MARK: - Tab 1: Provider Management

    private var providerManagementTab: some View {
        VStack(alignment: .leading, spacing: 12) {
            // Primary & Backup selection bar
            GroupBox("路由主备引擎") {
                HStack(spacing: 16) {
                    Picker("默认主引擎", selection: $viewModel.settings.translationSettings.primaryProvider) {
                        ForEach(ProviderIdentifier.onlineProviders) { pid in
                            Text(pid.displayName).tag(pid)
                        }
                    }
                    .frame(maxWidth: 260)

                    Picker("备用引擎", selection: Binding<ProviderIdentifier?>(
                        get: { viewModel.settings.translationSettings.backupProvider },
                        set: { viewModel.settings.translationSettings.backupProvider = $0 }
                    )) {
                        Text("无（直接降级 Argos）").tag(Optional<ProviderIdentifier>.none)
                        ForEach(ProviderIdentifier.onlineProviders) { pid in
                            Text(pid.displayName).tag(Optional(pid))
                        }
                    }
                    .frame(maxWidth: 260)
                }
                .padding(4)
            }

            // Left provider list + Right detail config
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("翻译引擎列表")
                        .font(.caption)
                        .foregroundColor(.secondary)

                    ForEach(ProviderIdentifier.allCases) { pid in
                        let cfg = viewModel.settings.translationSettings.config(for: pid)
                        let metric = viewModel.runtimeStatus.providerMetrics[pid]
                        Button(action: { selectedProvider = pid }) {
                            HStack(spacing: 8) {
                                Circle()
                                    .fill(healthColor(for: metric?.status ?? .unknown, enabled: cfg.isEnabled))
                                    .frame(width: 8, height: 8)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(pid.displayName)
                                        .font(.subheadline)
                                        .foregroundColor(.primary)
                                        .lineLimit(1)
                                    Text(cfg.isEnabled ? (pid.isOnlineProvider ? (viewModel.providerHasSavedKey[pid] == true ? "已启用 · 密钥已存钥匙串" : "已启用 · 未配置密钥") : "本地离线兜底") : "已禁用")
                                        .font(.caption2)
                                        .foregroundColor(.secondary)
                                }
                                Spacer()
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 6)
                            .background(selectedProvider == pid ? Color.accentColor.opacity(0.16) : Color.clear)
                            .cornerRadius(6)
                        }
                        .buttonStyle(.plain)
                    }
                    Spacer()
                }
                .frame(width: 210)
                .padding(8)
                .background(Color(nsColor: .controlBackgroundColor))
                .cornerRadius(8)

                providerDetailPanel(for: selectedProvider)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    @ViewBuilder
    private func providerDetailPanel(for pid: ProviderIdentifier) -> some View {
        let configBinding = Binding<ProviderConfig>(
            get: { viewModel.settings.translationSettings.config(for: pid) },
            set: { viewModel.settings.translationSettings.updateConfig($0) }
        )

        GroupBox(pid.displayName) {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    Toggle("启用此 Provider", isOn: configBinding.isEnabled)
                        .font(.subheadline)

                    if pid.isOnlineProvider {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("API Base URL")
                                .font(.caption)
                                .foregroundColor(.secondary)
                            TextField(pid.defaultBaseURL, text: configBinding.baseURL)
                                .textFieldStyle(.roundedBorder)
                                .font(.system(.caption, design: .monospaced))
                        }

                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text("API Key（安全存储于 macOS Keychain，绝不明文落盘）")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                                Spacer()
                                Text(viewModel.providerHasSavedKey[pid] == true ? "已保存" : "未配置")
                                    .font(.caption2)
                                    .foregroundColor(viewModel.providerHasSavedKey[pid] == true ? .green : .orange)
                            }
                            HStack(spacing: 6) {
                                SecureField("输入 \(pid.displayName) API Key", text: Binding(
                                    get: { viewModel.providerAPIKeyInputs[pid] ?? "" },
                                    set: { viewModel.providerAPIKeyInputs[pid] = $0 }
                                ))
                                .textFieldStyle(.roundedBorder)
                                .font(.caption)

                                Button("保存") {
                                    viewModel.saveProviderAPIKey(for: pid)
                                }
                                .controlSize(.small)

                                Button("清除") {
                                    viewModel.clearProviderAPIKey(for: pid)
                                }
                                .controlSize(.small)
                            }
                        }

                        VStack(alignment: .leading, spacing: 4) {
                            Text("主模型 ID（Model ID）")
                                .font(.caption)
                                .foregroundColor(.secondary)
                            TextField(pid.defaultModelID, text: configBinding.modelID)
                                .textFieldStyle(.roundedBorder)
                                .font(.system(.caption, design: .monospaced))
                        }

                        if pid != .deepl {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("备用模型 ID（完整性校验异常重试时优先使用）")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                                TextField(pid.defaultBackupModelID, text: configBinding.backupModelID)
                                    .textFieldStyle(.roundedBorder)
                                    .font(.system(.caption, design: .monospaced))
                            }
                        }
                    } else {
                        Text("Argos Translate 使用内置本地 Python 离线模型，无需网络与 API Key，在网络断开或在线 AI 超时/失败时自动兜底。")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }

                    Divider()

                    HStack {
                        Button(action: {
                            Task { await viewModel.testProviderConnection(pid) }
                        }) {
                            if viewModel.testingProvider == pid {
                                HStack(spacing: 4) {
                                    ProgressView().controlSize(.mini)
                                    Text("测试中…")
                                }
                            } else {
                                Text("连接与延迟测试")
                            }
                        }
                        .disabled(viewModel.testingProvider != nil)
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)

                        Spacer()
                    }

                    if let res = viewModel.providerTestResults[pid] {
                        HStack(alignment: .top, spacing: 6) {
                            Image(systemName: res.success ? "checkmark.circle.fill" : "xmark.octagon.fill")
                                .foregroundColor(res.success ? .green : .red)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(res.message)
                                    .font(.caption)
                                Text("延迟：\(res.latencyMs) ms · 模型：\(res.modelID)")
                                    .font(.caption2)
                                    .foregroundColor(.secondary)
                            }
                        }
                        .padding(6)
                        .background(Color(nsColor: .controlBackgroundColor))
                        .cornerRadius(6)
                    }
                }
                .padding(6)
            }
        }
    }

    // MARK: - Tab 2: Translation & Privacy Settings

    private var translationPolicyTab: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                GroupBox("路由与速度策略") {
                    VStack(alignment: .leading, spacing: 8) {
                        Toggle("在线 AI 优先（推荐）", isOn: $viewModel.settings.translationSettings.onlineFirstEnabled)
                        Toggle("Argos 离线兜底（在线超时/失败时自动回退本地模型）", isOn: $viewModel.settings.translationSettings.argosFallbackEnabled)
                        Toggle("纯离线模式（立即禁止所有外网翻译请求，仅使用本地 Argos）", isOn: $viewModel.settings.offlineMode)
                        Toggle("允许主引擎失败时自动切换备用 Provider", isOn: $viewModel.settings.translationSettings.autoSwitchProviderEnabled)
                        Toggle("自动选择最快可用 Provider（基于 EWMA 实测耗时，绝不同时并发扣费）", isOn: $viewModel.settings.translationSettings.autoSelectFastestEnabled)

                        HStack {
                            Text(String(format: "在线请求最大超时：%.1f 秒", viewModel.settings.translationSettings.requestTimeoutSeconds))
                                .font(.subheadline)
                            Spacer()
                            Slider(value: $viewModel.settings.translationSettings.requestTimeoutSeconds, in: 1.0...12.0, step: 0.5)
                                .frame(width: 220)
                        }
                    }
                    .padding(6)
                }

                GroupBox("语言、上下文与风格") {
                    VStack(alignment: .leading, spacing: 8) {
                        Picker("接收目标语言", selection: $viewModel.settings.incomingTargetLanguage) {
                            ForEach(LanguageCode.allCases) { lang in
                                Text(lang.displayName).tag(lang)
                            }
                        }
                        Picker("发送目标语言", selection: $viewModel.settings.defaultOutgoingTargetLanguage) {
                            ForEach(LanguageCode.allCases) { lang in
                                Text(lang.displayName).tag(lang)
                            }
                        }
                        Picker("AI 翻译风格", selection: $viewModel.settings.translationSettings.translationStyle) {
                            ForEach(TranslationStyle.allCases) { style in
                                Text(style.displayName).tag(style)
                            }
                        }
                        Stepper(
                            "携带上下文消息条数：\(viewModel.settings.translationSettings.maxContextMessages) 条（推荐 2～3 条）",
                            value: $viewModel.settings.translationSettings.maxContextMessages,
                            in: 0...5
                        )
                    }
                    .padding(6)
                }

                GroupBox("缓存与历史记录") {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Toggle("启用内存翻译缓存（默认不落盘）", isOn: $viewModel.settings.translationSettings.cacheEnabled)
                            Spacer()
                            Button("清空内存缓存") {
                                viewModel.clearTranslationCache()
                            }
                            .controlSize(.small)
                        }
                        let stats = viewModel.translationService.coordinator.cache.stats()
                        Text("内存缓存条目：\(stats.count) · 命中：\(stats.hits) · 未命中：\(stats.misses) · 并发合并：\(stats.coalesced)")
                            .font(.caption)
                            .foregroundColor(.secondary)

                        Divider()

                        HStack {
                            Toggle("保存本地翻译历史（默认关闭）", isOn: $viewModel.settings.saveHistoryEnabled)
                            Spacer()
                            if viewModel.settings.saveHistoryEnabled {
                                Button("清空历史") {
                                    viewModel.clearHistory()
                                }
                                .controlSize(.small)
                            }
                        }
                    }
                    .padding(6)
                }

                GroupBox("隐私与安全说明") {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("• 仅发送当前待翻译消息与最近 2～3 条必要上下文，绝不上传完整 WhatsApp 聊天记录。")
                        Text("• 自动脱敏联系人电话号码、邮箱与个人资料信息，绝不发送给第三方模型。")
                        Text("• 所有 API Key 仅保存于 macOS Keychain，绝不写入配置文件、源码或日志。")
                        Text("• 普通运行日志绝不记录聊天原文与译文；开启「纯离线模式」后立即停止一切在线请求。")
                        Text("• 请求失败时仅在您明确启用的主/备引擎与 Argos 间降级，绝不发送至未启用的第三方服务。")
                    }
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .padding(6)
                }
            }
        }
    }

    // MARK: - Tab 3: Runtime Status Monitor

    private var statusMonitorTab: some View {
        let status = viewModel.runtimeStatus
        return VStack(alignment: .leading, spacing: 12) {
            GroupBox("当前运行态") {
                Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 6) {
                    GridRow {
                        Text("当前使用引擎").foregroundColor(.secondary)
                        Text(status.activeProviderName).fontWeight(.medium)
                        Text("当前模型").foregroundColor(.secondary)
                        Text(status.activeModelID).font(.system(.caption, design: .monospaced))
                    }
                    GridRow {
                        Text("当前运行模式").foregroundColor(.secondary)
                        Text(status.runningModeDescription)
                        Text("最近翻译耗时").foregroundColor(.secondary)
                        if let ms = status.lastLatencyMs {
                            Text("\(ms) ms\(status.lastFromCache ? " (缓存命中)" : "")\(status.lastWasFallback ? " (已降级)" : "")")
                        } else {
                            Text("尚无翻译记录").foregroundColor(.secondary)
                        }
                    }
                    GridRow {
                        Text("Argos 离线引擎").foregroundColor(.secondary)
                        HStack(spacing: 5) {
                            Circle().fill(status.argosAvailable ? Color.green : Color.orange).frame(width: 8, height: 8)
                            Text(status.argosAvailable ? "可用" : "未就绪")
                        }
                        Text("当前网络状态").foregroundColor(.secondary)
                        HStack(spacing: 5) {
                            Circle().fill(status.isNetworkAvailable ? Color.green : Color.red).frame(width: 8, height: 8)
                            Text(status.isNetworkAvailable ? "在线" : "已断网")
                        }
                    }
                }
                .font(.caption)
                .padding(6)
            }

            GroupBox("各 Provider 健康与性能统计（EWMA / P50 / P95）") {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(ProviderIdentifier.allCases) { pid in
                        let cfg = viewModel.settings.translationSettings.config(for: pid)
                        let m = status.providerMetrics[pid] ?? ProviderHealthMetrics(providerID: pid)
                        HStack(spacing: 10) {
                            Circle()
                                .fill(healthColor(for: m.status, enabled: cfg.isEnabled))
                                .frame(width: 8, height: 8)
                            Text(pid.displayName)
                                .font(.caption)
                                .frame(width: 150, alignment: .leading)
                            Text(m.status.rawValue)
                                .font(.caption2)
                                .foregroundColor(.secondary)
                                .frame(width: 68, alignment: .leading)
                            Text("最近: \(m.lastLatencyMs.map { "\($0)ms" } ?? "-")")
                                .font(.system(.caption2, design: .monospaced))
                                .frame(width: 78, alignment: .leading)
                            Text("P50: \(m.p50LatencyMs.map { "\($0)ms" } ?? "-")")
                                .font(.system(.caption2, design: .monospaced))
                                .frame(width: 70, alignment: .leading)
                            Text("P95: \(m.p95LatencyMs.map { "\($0)ms" } ?? "-")")
                                .font(.system(.caption2, design: .monospaced))
                                .frame(width: 70, alignment: .leading)
                            Text("失败: \(m.recentFailureCount) (连\(m.consecutiveFailureCount))")
                                .font(.caption2)
                                .foregroundColor(m.consecutiveFailureCount > 0 ? .orange : .secondary)
                            Spacer()
                        }
                        if let err = m.lastErrorSummary, !err.isEmpty {
                            Text("  最近错误：\(err)")
                                .font(.caption2)
                                .foregroundColor(.orange)
                                .lineLimit(1)
                        }
                    }
                }
                .padding(6)
            }

            HStack {
                Button("刷新状态") {
                    Task {
                        await viewModel.refreshEngineAvailability()
                        viewModel.refreshRuntimeStatus()
                    }
                }
                .controlSize(.small)
                Spacer()
            }
            Spacer()
        }
    }

    private func healthColor(for status: ProviderHealthStatus, enabled: Bool) -> Color {
        guard enabled else { return .gray }
        switch status {
        case .healthy: return .green
        case .degraded: return .orange
        case .unhealthy: return .red
        case .unconfigured: return .yellow
        case .disabled: return .gray
        case .unknown: return .blue
        }
    }
}
