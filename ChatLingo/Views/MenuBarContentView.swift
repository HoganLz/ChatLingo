import SwiftUI
import AppKit
import ChatLingoShared

/// Reusable brand Logo view rendering ChatLingo's bundled AppIcon across menu bar popover, About panel, onboarding, and overlay.
public struct ChatLingoLogoView: View {
    public let size: CGFloat

    public init(size: CGFloat = 28) {
        self.size = size
    }

    private static let cachedAppIcon: NSImage? = {
        if let url = Bundle.main.url(forResource: "AppIcon", withExtension: "icns"),
           let img = NSImage(contentsOf: url) {
            return img
        }
        if let url = Bundle.main.url(forResource: "AppIcon-1024", withExtension: "png"),
           let img = NSImage(contentsOf: url) {
            return img
        }
        return NSApplication.shared.applicationIconImage
    }()

    public var body: some View {
        if let icon = Self.cachedAppIcon {
            Image(nsImage: icon)
                .resizable()
                .interpolation(.high)
                .aspectRatio(contentMode: .fit)
                .frame(width: size, height: size)
        } else {
            Image(systemName: "globe.asia.australia.fill")
                .font(.system(size: size * 0.78))
                .foregroundColor(.accentColor)
                .frame(width: size, height: size)
        }
    }
}

/// Native macOS Sequoia-style Menu Bar popover for ChatLingo settings and controls.
public struct MenuBarContentView: View {
    @ObservedObject var viewModel: AppViewModel

    public init(viewModel: AppViewModel) {
        self.viewModel = viewModel
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            // Header
            HStack(spacing: 8) {
                ChatLingoLogoView(size: 30)
                VStack(alignment: .leading, spacing: 2) {
                    Text("ChatLingo")
                        .font(.headline)
                    Text("WhatsApp 原生双向翻译")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                Spacer()
                Text(UpdateChecker.displayVersion)
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }

            Divider()

            // Status section
            GroupBox {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Circle()
                            .fill(viewModel.isWhatsAppRunning ? Color.green : Color.orange)
                            .frame(width: 8, height: 8)
                        Text(viewModel.isWhatsAppRunning ? "WhatsApp 运行中" : "WhatsApp 未运行")
                            .font(.caption)
                        Spacer()
                        Text(viewModel.currentContact)
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                    }

                    HStack {
                        Circle()
                            .fill(viewModel.isAccessibilityTrusted ? Color.green : Color.red)
                            .frame(width: 8, height: 8)
                        Text(viewModel.isAccessibilityTrusted ? "辅助功能权限：已授权" : "辅助功能权限：未授权")
                            .font(.caption)
                        Spacer()
                        if !viewModel.isAccessibilityTrusted {
                            Button("请求权限") {
                                viewModel.requestAccessibilityPermission()
                            }
                            .controlSize(.mini)
                        }
                    }

                    if !viewModel.isAccessibilityTrusted {
                        Text(viewModel.signingDiagnostics.diagnosisHint)
                            .font(.caption2)
                            .foregroundColor(.orange)
                    }

                    if viewModel.autoTranslateDegraded {
                        Text("提示：当前 WhatsApp 窗口无法可靠区分收发方向，自动翻译已安全降级为手动模式。")
                            .font(.caption2)
                            .foregroundColor(.orange)
                    }
                }
                .padding(4)
            }

            // Core toggles & language settings
            VStack(alignment: .leading, spacing: 8) {
                Toggle("自动翻译收到消息", isOn: $viewModel.settings.autoTranslateEnabled)
                Toggle("发送时自动翻译", isOn: $viewModel.settings.autoTranslateOutgoingEnabled)
                if viewModel.settings.autoTranslateOutgoingEnabled && !viewModel.autoSendInterceptorActive {
                    Text(viewModel.autoSendStatusMessage)
                        .font(.caption2)
                        .foregroundColor(.orange)
                }
                Toggle("消息下方跟随显示译文", isOn: $viewModel.showInlineTranslations)
                Button("立即翻译当前可见消息") {
                    Task { await viewModel.translateVisibleMessagesNow() }
                }
                .controlSize(.small)
                Toggle("自动识别原文语言", isOn: $viewModel.settings.autoDetectLanguage)

                if !viewModel.settings.autoDetectLanguage {
                    Picker("原文语言", selection: $viewModel.settings.manualSourceLanguage) {
                        ForEach(LanguageCode.allCases) { lang in
                            Text(lang.displayName).tag(lang)
                        }
                    }
                }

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
            }
            .font(.subheadline)

            Divider()

            // Translation engine settings
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("AI 多引擎路由：\(viewModel.runtimeStatus.runningModeDescription)")
                            .font(.caption)
                            .fontWeight(.medium)
                        HStack(spacing: 6) {
                            Text("当前：\(viewModel.runtimeStatus.activeProviderName)")
                            if let ms = viewModel.runtimeStatus.lastLatencyMs {
                                Text("· \(ms)ms")
                            }
                        }
                        .font(.caption2)
                        .foregroundColor(.secondary)
                    }
                    Spacer()
                    Button("AI 设置…") {
                        viewModel.openAISettings()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                Toggle("离线模式（禁止外网请求）", isOn: $viewModel.settings.offlineMode)
                    .font(.subheadline)

                HStack {
                    Toggle("保存本地翻译历史（默认关闭）", isOn: $viewModel.settings.saveHistoryEnabled)
                        .font(.subheadline)
                    if viewModel.settings.saveHistoryEnabled {
                        Button("清空") {
                            viewModel.clearHistory()
                        }
                        .controlSize(.mini)
                    }
                }
            }

            Divider()

            // Hotkey & actions
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("发送翻译快捷键：\(viewModel.settings.hotkeyDisplay)")
                        .font(.caption)
                    Text(viewModel.hotkeyRegistered ? "全局快捷键已启用（绝不自动发送）" : "快捷键注册失败")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
                Spacer()
                Button("翻译草稿") {
                    Task { await viewModel.triggerOutgoingTranslation() }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }

            HStack {
                Button("引导与模型") {
                    viewModel.openOnboarding()
                }
                .controlSize(.small)

                Button("刷新状态") {
                    Task {
                        await viewModel.refreshEngineAvailability()
                        await viewModel.modelManager.refreshInstalledModels()
                    }
                }
                .controlSize(.small)

                Button("关于") {
                    NSApp.activate(ignoringOtherApps: true)
                    let icon = Bundle.main.url(forResource: "AppIcon", withExtension: "icns")
                        .flatMap { NSImage(contentsOf: $0) }
                        ?? NSApplication.shared.applicationIconImage
                    NSApp.orderFrontStandardAboutPanel(options: [
                        .applicationName: "ChatLingo",
                        .applicationVersion: UpdateChecker.currentVersion,
                        .version: UpdateChecker.buildNumber,
                        .applicationIcon: icon as Any,
                        .credits: NSAttributedString(
                            string: "WhatsApp 原生实时双向翻译助手\nBundle ID: com.chatlingo.macos",
                            attributes: [.font: NSFont.systemFont(ofSize: 11)]
                        )
                    ])
                }
                .controlSize(.small)

                Spacer()

                Text(UpdateChecker.displayVersion)
                    .font(.caption2)
                    .foregroundColor(.secondary)

                Button("退出") {
                    NSApplication.shared.terminate(nil)
                }
                .controlSize(.small)
            }
        }
        .padding(14)
        .frame(width: 350)
    }
}
