import SwiftUI
import AppKit

/// First-launch onboarding window guiding Accessibility permission, offline model download, and quick usage.
@MainActor
public final class OnboardingWindowController {
    private var window: NSWindow?

    public init() {}

    public func show(viewModel: AppViewModel) {
        if let existing = window {
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 500),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        win.title = "欢迎使用 ChatLingo"
        win.center()
        win.isReleasedWhenClosed = false
        win.contentView = NSHostingView(rootView: OnboardingView(viewModel: viewModel) { [weak win] in
            win?.close()
        })
        self.window = win
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
}

public struct OnboardingView: View {
    @ObservedObject var viewModel: AppViewModel
    @ObservedObject var modelManager: ModelDownloadManager
    let onFinish: () -> Void

    public init(viewModel: AppViewModel, onFinish: @escaping () -> Void) {
        self.viewModel = viewModel
        self.modelManager = viewModel.modelManager
        self.onFinish = onFinish
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                ChatLingoLogoView(size: 44)
                VStack(alignment: .leading, spacing: 2) {
                    Text("欢迎使用 ChatLingo \(UpdateChecker.displayVersion)")
                        .font(.title2.bold())
                    Text("无需 Python、Homebrew 或 Xcode，开箱即用的 WhatsApp 原生翻译助手")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }

            Divider()

            // Step 1: Accessibility Permission
            GroupBox("第一步：授予辅助功能权限") {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Image(systemName: viewModel.isAccessibilityTrusted ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                            .foregroundColor(viewModel.isAccessibilityTrusted ? .green : .orange)
                        Text(viewModel.isAccessibilityTrusted ? "已获得辅助功能权限" : "尚未授权辅助功能权限")
                            .font(.subheadline.bold())
                        Spacer()
                        Button("打开系统设置") {
                            viewModel.openAccessibilitySettings()
                        }
                        Button("立即检测") {
                            viewModel.requestAccessibilityPermission()
                        }
                    }
                    Text("用于读取当前 WhatsApp 聊天窗口消息与替换发送草稿；绝不读取私有数据库、不记录键盘输入、绝不自动发送消息。")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                .padding(6)
            }

            // Step 2: Offline Model Download
            GroupBox("第二步：离线翻译模型管理（支持缓存与失败重试）") {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text(modelManager.runtimeStatusMessage)
                            .font(.caption)
                            .foregroundColor(.secondary)
                        Spacer()
                        Button("刷新状态") {
                            Task { await modelManager.refreshInstalledModels() }
                        }
                        .controlSize(.small)
                    }

                    ForEach(ModelDownloadManager.defaultPacks.prefix(4)) { pack in
                        HStack {
                            Text(pack.title)
                                .font(.subheadline)
                            Spacer()
                            packActionView(for: pack)
                        }
                    }
                }
                .padding(6)
            }

            // Step 3: Usage & Uninstall summary
            GroupBox("使用提示与卸载说明") {
                VStack(alignment: .leading, spacing: 4) {
                    Text("• 发送翻译：在 WhatsApp 输入中文后按 ⌥⌘T → 预览 → 点击「替换为译文」→ 手动点击发送。")
                    Text("• 完整卸载：将 ChatLingo.app 移至废纸篓，并删除 ~/Library/Application Support/ChatLingo。")
                }
                .font(.caption)
                .foregroundColor(.secondary)
                .padding(4)
            }

            Spacer()

            HStack {
                Spacer()
                Button("开始使用 ChatLingo") {
                    viewModel.markOnboardingCompleted()
                    onFinish()
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(18)
        .frame(width: 520, height: 500)
        .task {
            await modelManager.refreshInstalledModels()
        }
    }

    @ViewBuilder
    private func packActionView(for pack: OfflineModelPack) -> some View {
        switch modelManager.states[pack.id] ?? .notInstalled {
        case .installed:
            Label("已安装", systemImage: "checkmark.circle.fill")
                .font(.caption)
                .foregroundColor(.green)
        case .downloading(let progress, let stage):
            HStack(spacing: 6) {
                ProgressView(value: progress)
                    .frame(width: 80)
                Text(stage)
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }
        case .failed(let message):
            HStack(spacing: 6) {
                Text(message)
                    .font(.caption2)
                    .foregroundColor(.red)
                    .lineLimit(1)
                Button("重试") {
                    Task { await modelManager.downloadModel(pack, offlineMode: viewModel.settings.offlineMode) }
                }
                .controlSize(.small)
            }
        case .notInstalled:
            Button("下载模型") {
                Task { await modelManager.downloadModel(pack, offlineMode: viewModel.settings.offlineMode) }
            }
            .controlSize(.small)
        }
    }
}
