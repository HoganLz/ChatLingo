import Foundation
import AppKit
import SwiftUI
import os
import ChatLingoShared

/// Central MainActor view model coordinating WhatsApp monitoring, translation, overlay, and settings.
@MainActor
public final class AppViewModel: ObservableObject {
    private static let settingsKey = "com.chatlingo.settings.v1"
    private static let axLogger = Logger(subsystem: "com.chatlingo.macos", category: "Accessibility")

    @Published public var settings: AppSettings {
        didSet {
            persistSettings()
            overlayController.updateAppearance(
                opacity: settings.overlayOpacity,
                pinned: settings.overlayPinned
            )
            messageOverlayManager?.setOpacity(settings.overlayOpacity)
        }
    }

    @Published public var showInlineTranslations: Bool = true {
        didSet {
            messageOverlayManager?.setEnabled(showInlineTranslations)
            refreshInlineTrackingFlag()
        }
    }

    @Published public var isWhatsAppRunning: Bool = false
    @Published public var isAccessibilityTrusted: Bool = false
    @Published public var signingDiagnostics: RuntimeSigningDiagnostics = AccessibilityHelper.collectRuntimeSigningDiagnostics()
    @Published public var currentContact: String = "未检测到活跃聊天"
    @Published public var directionReliable: Bool = false
    @Published public var autoTranslateDegraded: Bool = false
    @Published public var statusMessage: String = "正在初始化..."
    @Published public var engineAvailability: [TranslationEngineType: ProviderAvailability] = [:]
    @Published public var latestItems: [TranslationDisplayItem] = []
    @Published public var outgoingPreview: OutgoingDraftPreview?
    @Published public var outgoingTargetOverride: LanguageCode = .en
    /// Temporarily kept in memory ONLY for the "恢复中文原文" button.
    @Published public var lastReplacedOriginalDraft: String?
    @Published public var manualInputText: String = ""
    @Published public var errorBanner: String?
    @Published public var infoBanner: String?
    @Published public var libreTranslateAPIKeyInput: String = ""
    @Published public var isTranslating: Bool = false
    @Published public var hotkeyRegistered: Bool = false
    @Published public var autoSendInterceptorActive: Bool = false
    @Published public var autoSendStatusMessage: String = "未启动"
    @Published public var runtimeStatus: TranslationRuntimeStatus = TranslationRuntimeStatus()
    @Published public var providerAPIKeyInputs: [ProviderIdentifier: String] = [:]
    @Published public var providerHasSavedKey: [ProviderIdentifier: Bool] = [:]
    @Published public var providerTestResults: [ProviderIdentifier: ProviderConnectionTestResult] = [:]
    @Published public var testingProvider: ProviderIdentifier?

    public let sqliteStore: SQLiteStore
    public let inspector: WhatsAppInspector
    public let translationService: TranslationService
    public let draftRegistry: SentOriginalDraftRegistry
    public let incomingMonitor: IncomingMessageMonitor
    public let outgoingAssistant: OutgoingTranslationAssistant
    public let autoSendInterceptor: OutgoingAutoSendInterceptor
    public let hotkeyManager: HotkeyManager
    public let overlayController: FloatingOverlayController
    public private(set) var messageOverlayManager: MessageTranslationOverlayManager!
    public let modelManager: ModelDownloadManager
    public let onboardingController: OnboardingWindowController
    public let aiSettingsController: AISettingsWindowController

    private var settingsBox: SettingsBox
    private let inlineTrackingBox = AtomicBoolBox(false)

    private func refreshInlineTrackingFlag() {
        let active = showInlineTranslations && (messageOverlayManager?.hasActiveTranslations ?? false)
        inlineTrackingBox.value = active
    }

    public init() {
        var loaded = Self.loadSettings()
        if loaded.selectedEngine == .apple && !AppleTranslationProvider.isRuntimeSupportedOnCurrentOS {
            loaded.selectedEngine = .argos
        }
        self.settings = loaded
        let box = SettingsBox(loaded)
        self.settingsBox = box

        self.sqliteStore = SQLiteStore()
        self.inspector = WhatsAppInspector()
        self.translationService = TranslationService(
            settingsProvider: { box.value },
            persistentCacheStore: sqliteStore
        )
        self.draftRegistry = SentOriginalDraftRegistry()
        self.incomingMonitor = IncomingMessageMonitor(
            inspector: inspector,
            translationService: translationService,
            sqliteStore: sqliteStore,
            draftRegistry: draftRegistry,
            settingsProvider: { box.value }
        )
        self.outgoingAssistant = OutgoingTranslationAssistant(
            inspector: inspector,
            translationService: translationService,
            sqliteStore: sqliteStore,
            settingsProvider: { box.value }
        )
        self.autoSendInterceptor = OutgoingAutoSendInterceptor(
            inspector: inspector,
            translationService: translationService,
            draftRegistry: draftRegistry,
            settingsProvider: { box.value }
        )
        self.hotkeyManager = HotkeyManager()
        self.overlayController = FloatingOverlayController()
        self.modelManager = ModelDownloadManager()
        self.onboardingController = OnboardingWindowController()
        self.aiSettingsController = AISettingsWindowController()
        self.libreTranslateAPIKeyInput = KeychainStore.load(key: "libretranslate_api_key") ?? ""
        self.outgoingTargetOverride = loaded.defaultOutgoingTargetLanguage

        for pid in ProviderIdentifier.onlineProviders {
            let saved = KeychainStore.load(key: pid.keychainAccountKey) ?? ""
            self.providerHasSavedKey[pid] = !saved.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            self.providerAPIKeyInputs[pid] = saved.isEmpty ? "" : saved
        }
        self.runtimeStatus = translationService.coordinator.currentRuntimeStatus()

        if loaded.saveHistoryEnabled {
            self.latestItems = sqliteStore.fetchRecentHistory(limit: 20)
        }

        self.messageOverlayManager = MessageTranslationOverlayManager(
            onCopy: { [weak self] text in
                self?.copyToClipboard(text)
            },
            onRetranslate: { [weak self] entry in
                Task { @MainActor [weak self] in
                    await self?.retranslateMessage(entry)
                }
            }
        )
        self.messageOverlayManager.setOpacity(loaded.overlayOpacity)

        wireCallbacks()
    }

    private func wireCallbacks() {
        incomingMonitor.onStateChanged = { [weak self] update in
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                self.isWhatsAppRunning = update.isWhatsAppRunning
                self.isAccessibilityTrusted = update.isAccessibilityTrusted
                self.currentContact = update.currentContact ?? "未检测到活跃聊天"
                self.directionReliable = update.directionReliable
                self.autoTranslateDegraded = update.autoTranslateDegraded
                self.statusMessage = update.statusMessage
            }
        }

        incomingMonitor.onSnapshotCached = { [weak self] snapshot in
            self?.autoSendInterceptor.updateCachedSnapshot(snapshot)
        }

        incomingMonitor.onLayoutUpdated = { [weak self] snapshot, isWhatsAppVisible, scrollEvent in
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                self.messageOverlayManager?.updateLayout(
                    snapshot: snapshot,
                    isWhatsAppVisible: isWhatsAppVisible,
                    scrollEvent: scrollEvent
                )
                self.refreshInlineTrackingFlag()
            }
        }

        let trackingBox = inlineTrackingBox
        incomingMonitor.hasActiveInlineOverlaysProvider = {
            trackingBox.value
        }

        incomingMonitor.onConversationSwitched = { [weak self] convID, generation in
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                self.messageOverlayManager?.switchConversation(to: convID, generation: generation)
                self.refreshInlineTrackingFlag()
            }
        }

        incomingMonitor.onInlineTranslationProduced = { [weak self] item, conversationID, generation in
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                self.messageOverlayManager?.upsertTranslation(
                    item: item,
                    conversationID: conversationID,
                    expectedGeneration: generation
                )
                self.refreshInlineTrackingFlag()
            }
        }

        autoSendInterceptor.onStatusChanged = { [weak self] active, msg in
            Task { @MainActor [weak self] in
                self?.autoSendInterceptorActive = active
                self?.autoSendStatusMessage = msg
            }
        }

        autoSendInterceptor.onError = { [weak self] err in
            Task { @MainActor [weak self] in
                self?.errorBanner = err
            }
        }

        autoSendInterceptor.onComposerErrorToast = { [weak self] msg, composerFrame in
            Task { @MainActor [weak self] in
                self?.messageOverlayManager?.showComposerErrorToast(message: msg, composerAXFrame: composerFrame)
            }
        }

        autoSendInterceptor.onComposerTranslatingStatus = { [weak self] msg, composerFrame in
            Task { @MainActor [weak self] in
                if let msg = msg {
                    self?.messageOverlayManager?.showComposerTranslatingStatus(message: msg, composerAXFrame: composerFrame)
                } else {
                    self?.messageOverlayManager?.hideComposerStatus()
                }
            }
        }

        translationService.coordinator.onRuntimeStatusChanged = { [weak self] status in
            Task { @MainActor [weak self] in
                self?.runtimeStatus = status
            }
        }

        autoSendInterceptor.onOutgoingSent = { [weak self] convID, sendTaskID in
            self?.incomingMonitor.schedulePostSendIncrementalScan(conversationID: convID, sendTaskID: sendTaskID)
        }

        incomingMonitor.onTranslationProduced = { [weak self] item in
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                self.latestItems.insert(item, at: 0)
                if self.latestItems.count > 30 {
                    self.latestItems.removeLast(self.latestItems.count - 30)
                }
                self.errorBanner = nil
                // Inline WhatsApp translations render exclusively underneath their message bubbles;
                // never pop up the legacy standalone floating translation list window automatically.
            }
        }

        incomingMonitor.onError = { [weak self] message in
            Task { @MainActor [weak self] in
                self?.errorBanner = message
            }
        }
    }

    private var hasStarted: Bool = false
    private let instanceID: String = String(UUID().uuidString.prefix(8))

    public func start() {
        guard !hasStarted else { return }
        hasStarted = true

        let diag = AccessibilityHelper.collectRuntimeSigningDiagnostics()
        signingDiagnostics = diag
        isAccessibilityTrusted = diag.isAccessibilityTrusted
        Self.axLogger.info("Startup single AppViewModel instance=\(self.instanceID, privacy: .public) AX/Signing diagnostics: \(diag.formattedSummary, privacy: .public)")
        if !diag.isAccessibilityTrusted {
            Self.axLogger.warning("Accessibility not trusted: \(diag.diagnosisHint, privacy: .public)")
        }

        overlayController.configure(viewModel: self)
        overlayController.updateAppearance(
            opacity: settings.overlayOpacity,
            pinned: settings.overlayPinned
        )

        hotkeyRegistered = hotkeyManager.registerDefaultHotkey { [weak self] in
            Task { @MainActor [weak self] in
                await self?.triggerOutgoingTranslation()
            }
        }

        incomingMonitor.start()
        autoSendInterceptor.start()
        Task {
            await refreshEngineAvailability()
            await modelManager.refreshInstalledModels()
        }

        if !settings.hasCompletedOnboarding || !AccessibilityHelper.isAccessibilityTrusted(prompt: false) {
            onboardingController.show(viewModel: self)
        }

        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.shutdown()
            }
        }
    }

    /// Gracefully stops monitors, global hotkeys, auto-send interceptor, inline overlays, and local translation subprocesses on exit.
    public func shutdown() {
        incomingMonitor.stop()
        autoSendInterceptor.stop()
        hotkeyManager.unregister()
        messageOverlayManager?.hideAllPanels()
        draftRegistry.clearAll()
        translationService.cleanupOnExit()
    }

    public func openOnboarding() {
        onboardingController.show(viewModel: self)
    }

    public func openAISettings() {
        refreshRuntimeStatus()
        aiSettingsController.show(viewModel: self)
    }

    public func refreshRuntimeStatus() {
        runtimeStatus = translationService.coordinator.currentRuntimeStatus()
    }

    public func saveProviderAPIKey(for provider: ProviderIdentifier) {
        let value = (providerAPIKeyInputs[provider] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let ok = KeychainStore.save(key: provider.keychainAccountKey, value: value)
        providerHasSavedKey[provider] = ok && !value.isEmpty
        infoBanner = ok ? "\(provider.displayName) API Key 已安全保存至 macOS 钥匙串" : "钥匙串保存失败"
        refreshRuntimeStatus()
    }

    public func clearProviderAPIKey(for provider: ProviderIdentifier) {
        _ = KeychainStore.delete(key: provider.keychainAccountKey)
        providerAPIKeyInputs[provider] = ""
        providerHasSavedKey[provider] = false
        infoBanner = "已从钥匙串删除 \(provider.displayName) API Key"
        refreshRuntimeStatus()
    }

    public func testProviderConnection(_ provider: ProviderIdentifier) async {
        testingProvider = provider
        defer { testingProvider = nil }
        let res = await translationService.coordinator.testProviderConnection(provider)
        providerTestResults[provider] = res
        refreshRuntimeStatus()
    }

    public func clearTranslationCache() {
        translationService.coordinator.cache.clear()
        infoBanner = "已清空内存翻译缓存"
    }

    public func markOnboardingCompleted() {
        settings.hasCompletedOnboarding = true
    }

    public func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    public func requestAccessibilityPermission() {
        let trusted = AccessibilityHelper.isAccessibilityTrusted(prompt: true)
        let diag = AccessibilityHelper.collectRuntimeSigningDiagnostics()
        signingDiagnostics = diag
        isAccessibilityTrusted = trusted || diag.isAccessibilityTrusted
        Self.axLogger.info("Refreshed AX/Signing diagnostics: \(diag.formattedSummary, privacy: .public)")
        if !trusted {
            infoBanner = "请在“系统设置 → 隐私与安全性 → 辅助功能”中勾选 ChatLingo"
        } else {
            infoBanner = "辅助功能权限已开启"
        }
    }

    public func refreshEngineAvailability() async {
        engineAvailability = await translationService.checkAllAvailability()
    }

    public func showOverlay() {
        overlayController.show()
    }

    public func translateVisibleMessagesNow() async {
        await incomingMonitor.translateVisibleMessagesNow()
    }

    public func retranslateMessage(_ entry: InlineTranslationEntry) async {
        await incomingMonitor.retranslateMessage(
            conversationID: entry.conversationID,
            messageID: entry.messageID,
            sourceText: entry.sourceText,
            contactName: entry.contactName,
            direction: entry.direction
        )
    }

    public func toggleOverlay() {
        overlayController.toggle()
    }

    public func triggerOutgoingTranslation(explicitText: String? = nil, targetOverride: LanguageCode? = nil) async {
        isTranslating = true
        errorBanner = nil
        infoBanner = nil
        defer { isTranslating = false }

        do {
            let preview = try await outgoingAssistant.prepareDraftPreview(
                explicitText: explicitText,
                targetLanguageOverride: targetOverride
            )
            outgoingPreview = preview
            outgoingTargetOverride = preview.targetLanguage
            showOverlay()
        } catch {
            errorBanner = error.localizedDescription
            showOverlay()
        }
    }

    public func retranslateOutgoingPreview(to newTarget: LanguageCode) async {
        guard let current = outgoingPreview else { return }
        outgoingTargetOverride = newTarget
        await triggerOutgoingTranslation(explicitText: current.sourceText, targetOverride: newTarget)
    }

    public func confirmOutgoingTranslation() {
        guard let preview = outgoingPreview else { return }
        let outcome = outgoingAssistant.applyConfirmedTranslation(preview)
        lastReplacedOriginalDraft = outgoingAssistant.lastReplacedOriginalDraft
        switch outcome {
        case .replacedViaAccessibility:
            infoBanner = "已全部替换为译文（输入框无中文残留，未自动发送，请手动点击发送）"
        case .copiedToClipboardForManualPaste:
            infoBanner = "已复制完整译文到剪贴板，请在 WhatsApp 输入框按 ⌘A 后 ⌘V 完整替换（未自动发送）"
        }
        outgoingPreview = nil
    }

    public func restoreOriginalChineseDraft() {
        guard let outcome = outgoingAssistant.restoreOriginalDraft() else { return }
        switch outcome {
        case .replacedViaAccessibility:
            infoBanner = "已恢复中文原文到 WhatsApp 输入框"
        case .copiedToClipboardForManualPaste:
            infoBanner = "已复制中文原文到剪贴板，请在 WhatsApp 输入框按 ⌘A 后 ⌘V 恢复"
        }
    }

    public func cancelOutgoingTranslation() {
        outgoingPreview = nil
    }

    public func translateManualIncoming() async {
        let text = manualInputText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        isTranslating = true
        errorBanner = nil
        defer { isTranslating = false }

        await incomingMonitor.translateManualIncoming(text: text, contactName: currentContact)
        manualInputText = ""
    }

    public func copyToClipboard(_ text: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
        infoBanner = "已复制译文到剪贴板"
    }

    public func saveLibreTranslateAPIKey() {
        let ok = KeychainStore.save(key: "libretranslate_api_key", value: libreTranslateAPIKeyInput)
        infoBanner = ok ? "API Key 已安全保存至 macOS 钥匙串" : "钥匙串保存失败"
    }

    public func clearHistory() {
        sqliteStore.clearHistory()
        latestItems.removeAll()
        infoBanner = "已清空本地翻译历史"
    }

    private func persistSettings() {
        settingsBox.value = settings
        if let data = try? JSONEncoder().encode(settings) {
            UserDefaults.standard.set(data, forKey: Self.settingsKey)
        }
        runtimeStatus = translationService.coordinator.currentRuntimeStatus()
    }

    private static func loadSettings() -> AppSettings {
        guard let data = UserDefaults.standard.data(forKey: settingsKey),
              let decoded = try? JSONDecoder().decode(AppSettings.self, from: data) else {
            return AppSettings()
        }
        return decoded
    }
}

/// Thread-safe box allowing non-MainActor background services to read latest AppSettings.
private final class SettingsBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: AppSettings

    init(_ value: AppSettings) {
        self._value = value
    }

    var value: AppSettings {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _value
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            _value = newValue
        }
    }
}

private final class AtomicBoolBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: Bool

    init(_ value: Bool) {
        self._value = value
    }

    var value: Bool {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _value
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            _value = newValue
        }
    }
}
