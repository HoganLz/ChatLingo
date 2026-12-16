import Foundation
import AppKit
import SwiftUI
import ChatLingoShared

/// Controls the native floating NSPanel overlay positioned cleanly away from WhatsApp's bottom composer.
@MainActor
public final class FloatingOverlayController {
    private var panel: NSPanel?

    public init() {}

    public func configure(viewModel: AppViewModel) {
        guard panel == nil else { return }

        let contentRect = NSRect(x: 0, y: 0, width: 390, height: 340)
        let styleMask: NSWindow.StyleMask = [.titled, .closable, .resizable, .utilityWindow, .nonactivatingPanel]
        let p = NSPanel(
            contentRect: contentRect,
            styleMask: styleMask,
            backing: .buffered,
            defer: false
        )
        p.title = "ChatLingo 翻译悬浮窗"
        p.isFloatingPanel = true
        p.level = .floating
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        p.isMovableByWindowBackground = true
        p.hidesOnDeactivate = false
        p.titlebarAppearsTransparent = true
        p.isOpaque = false
        p.backgroundColor = NSColor.windowBackgroundColor.withAlphaComponent(0.95)
        p.minSize = NSSize(width: 320, height: 220)

        let hosting = NSHostingView(rootView: FloatingOverlayView(viewModel: viewModel))
        p.contentView = hosting

        positionSafelyTopRight(panel: p)
        self.panel = p
    }

    public func updateAppearance(opacity: Double, pinned: Bool) {
        guard let panel = panel else { return }
        panel.alphaValue = CGFloat(max(0.35, min(1.0, opacity)))
        panel.level = pinned ? .floating : .normal
    }

    public func show() {
        panel?.orderFront(nil)
    }

    public func toggle() {
        guard let panel = panel else { return }
        if panel.isVisible {
            panel.orderOut(nil)
        } else {
            panel.orderFront(nil)
        }
    }

    /// Places the overlay in the upper-right quadrant so it never obstructs WhatsApp's bottom input box.
    private func positionSafelyTopRight(panel: NSPanel) {
        guard let screen = NSScreen.main else { return }
        let visible = screen.visibleFrame
        let x = visible.maxX - panel.frame.width - 24
        let y = visible.maxY - panel.frame.height - 48
        panel.setFrameOrigin(NSPoint(x: max(visible.minX + 20, x), y: max(visible.minY + 180, y)))
    }
}

/// SwiftUI view rendered inside the floating overlay panel.
public struct FloatingOverlayView: View {
    @ObservedObject var viewModel: AppViewModel

    public init(viewModel: AppViewModel) {
        self.viewModel = viewModel
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            headerBar

            if let error = viewModel.errorBanner {
                Text(error)
                    .font(.caption)
                    .foregroundColor(.red)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.red.opacity(0.1))
                    .cornerRadius(8)
            }

            if let info = viewModel.infoBanner {
                Text(info)
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Color.accentColor.opacity(0.08))
                    .cornerRadius(6)
            }

            if let preview = viewModel.outgoingPreview {
                outgoingPreviewCard(preview)
            } else if viewModel.lastReplacedOriginalDraft != nil {
                HStack {
                    Image(systemName: "arrow.uturn.backward.circle")
                        .foregroundColor(.accentColor)
                    Text("已替换为译文（中文原文仅暂存内存）")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Spacer()
                    Button("恢复中文原文") {
                        viewModel.restoreOriginalChineseDraft()
                    }
                    .controlSize(.small)
                }
                .padding(8)
                .background(Color(NSColor.controlBackgroundColor))
                .cornerRadius(8)
            }

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    if viewModel.latestItems.isEmpty {
                        VStack(spacing: 6) {
                            Image(systemName: "text.bubble")
                                .font(.title2)
                                .foregroundColor(.secondary)
                            Text("暂无翻译结果")
                                .font(.subheadline)
                                .foregroundColor(.secondary)
                            Text("收到新消息时自动展示，或按 ⌥⌘T 翻译草稿 / 下方手动输入。")
                                .font(.caption)
                                .foregroundColor(.secondary)
                                .multilineTextAlignment(.center)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 24)
                    } else {
                        ForEach(viewModel.latestItems) { item in
                            translationCard(item)
                        }
                    }
                }
            }

            Divider()

            manualTranslateBar
        }
        .padding(12)
        .frame(minWidth: 320, minHeight: 220)
    }

    private var headerBar: some View {
        HStack(spacing: 8) {
            ChatLingoLogoView(size: 18)
            Text(viewModel.currentContact)
                .font(.headline)
                .lineLimit(1)
            Spacer()
            Button {
                viewModel.settings.overlayPinned.toggle()
            } label: {
                Image(systemName: viewModel.settings.overlayPinned ? "pin.fill" : "pin.slash")
            }
            .buttonStyle(.borderless)
            .help(viewModel.settings.overlayPinned ? "已置顶悬浮" : "取消置顶")

            Slider(value: $viewModel.settings.overlayOpacity, in: 0.45...1.0)
                .frame(width: 68)
                .help("调整悬浮窗透明度")
        }
    }

    private func outgoingPreviewCard(_ preview: OutgoingDraftPreview) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("发送前译文预览", systemImage: "paperplane.circle")
                    .font(.subheadline.bold())
                Spacer()
                Picker("目标", selection: $viewModel.outgoingTargetOverride) {
                    ForEach(LanguageCode.allCases) { lang in
                        Text(lang.shortLabel).tag(lang)
                    }
                }
                .labelsHidden()
                .frame(width: 82)
                .onChange(of: viewModel.outgoingTargetOverride) { _, newLang in
                    Task {
                        await viewModel.retranslateOutgoingPreview(to: newLang)
                    }
                }
            }

            Text("原文 (\(preview.sourceLanguage.shortLabel)): \(preview.sourceText)")
                .font(.caption)
                .foregroundColor(.secondary)

            Text(preview.translatedText)
                .font(.body)
                .textSelection(.enabled)
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.accentColor.opacity(0.1))
                .cornerRadius(6)

            HStack {
                Text("整段替换，绝不自动发送")
                    .font(.caption2)
                    .foregroundColor(.secondary)
                Spacer()
                Button("取消") {
                    viewModel.cancelOutgoingTranslation()
                }
                Button("替换为译文") {
                    viewModel.confirmOutgoingTranslation()
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(10)
        .background(Color(NSColor.controlBackgroundColor))
        .cornerRadius(10)
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(Color.accentColor.opacity(0.35), lineWidth: 1)
        )
    }

    private func translationCard(_ item: TranslationDisplayItem) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text("\(item.sourceLanguage.shortLabel) → \(item.targetLanguage.shortLabel)")
                    .font(.caption2.bold())
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.accentColor.opacity(0.15))
                    .cornerRadius(4)

                Text(item.providerName)
                    .font(.caption2)
                    .foregroundColor(.secondary)

                Spacer()

                Button {
                    viewModel.copyToClipboard(item.translatedText)
                } label: {
                    Image(systemName: "doc.on.doc")
                }
                .buttonStyle(.borderless)
                .help("复制译文")
            }

            Text(item.sourceText)
                .font(.caption)
                .foregroundColor(.secondary)
                .textSelection(.enabled)

            Text(item.translatedText)
                .font(.body)
                .textSelection(.enabled)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(NSColor.controlBackgroundColor).opacity(0.85))
        .cornerRadius(8)
    }

    private var manualTranslateBar: some View {
        HStack(spacing: 6) {
            TextField("输入或粘贴文本（自动识别中英互译）...", text: $viewModel.manualInputText)
                .textFieldStyle(.roundedBorder)
                .onSubmit {
                    Task { await viewModel.translateManualIncoming() }
                }

            Button("智能翻译") {
                Task { await viewModel.translateManualIncoming() }
            }
            .disabled(viewModel.manualInputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || viewModel.isTranslating)

            Button("翻译并替换草稿") {
                let text = viewModel.manualInputText
                Task { await viewModel.triggerOutgoingTranslation(explicitText: text) }
            }
            .disabled(viewModel.manualInputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || viewModel.isTranslating)
            .help("生成译文预览，用户确认后整段替换 WhatsApp 输入框，绝不自动发送")
        }
    }
}
