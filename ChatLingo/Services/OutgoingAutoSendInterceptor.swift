import Foundation
import AppKit
import CoreGraphics
import os
import ChatLingoShared

/// Memory-only record linking a translated outgoing message to the user's original draft.
/// Never persisted to disk or SQLite.
public struct SentOriginalDraftRecord: Equatable, Sendable {
    public let sendTaskID: UUID
    public let conversationID: String
    public let sentText: String
    public let originalDraft: String
    public let sourceLanguage: LanguageCode
    public let targetLanguage: LanguageCode
    public let recordedAt: Date

    public init(
        sendTaskID: UUID = UUID(),
        conversationID: String,
        sentText: String,
        originalDraft: String,
        sourceLanguage: LanguageCode,
        targetLanguage: LanguageCode,
        recordedAt: Date = Date()
    ) {
        self.sendTaskID = sendTaskID
        self.conversationID = conversationID
        self.sentText = sentText
        self.originalDraft = originalDraft
        self.sourceLanguage = sourceLanguage
        self.targetLanguage = targetLanguage
        self.recordedAt = recordedAt
    }
}

/// Thread-safe, memory-only registry mapping sent translated text back to the user's original draft
/// and its `sendTaskID` so ChatLingo displays "原文" beneath the right-aligned outgoing English bubble
/// without ever re-translating the newly sent English message.
public final class SentOriginalDraftRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private var recordsByKey: [String: [SentOriginalDraftRecord]] = [:]

    public init() {}

    private func makeKey(conversationID: String, sentText: String) -> String {
        let cid = conversationID.trimmingCharacters(in: .whitespacesAndNewlines)
        let norm = sentText
            .replacingOccurrences(of: "’", with: "'")
            .replacingOccurrences(of: "‘", with: "'")
            .replacingOccurrences(of: "“", with: "\"")
            .replacingOccurrences(of: "”", with: "\"")
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
            .lowercased()
        return "\(cid)::\(norm)"
    }

    public func record(_ entry: SentOriginalDraftRecord) {
        let key = makeKey(conversationID: entry.conversationID, sentText: entry.sentText)
        lock.lock()
        var list = recordsByKey[key] ?? []
        list.append(entry)
        // Bound memory per key
        if list.count > 10 { list.removeFirst(list.count - 10) }
        recordsByKey[key] = list
        lock.unlock()
    }

    /// Looks up (and consumes the oldest matching entry) for a newly observed outgoing bubble.
    public func consumeMatch(conversationID: String, sentText: String) -> SentOriginalDraftRecord? {
        let key = makeKey(conversationID: conversationID, sentText: sentText)
        lock.lock()
        defer { lock.unlock() }
        guard var list = recordsByKey[key], !list.isEmpty else { return nil }
        let matched = list.removeFirst()
        if list.isEmpty {
            recordsByKey.removeValue(forKey: key)
        } else {
            recordsByKey[key] = list
        }
        return matched
    }

    public func clearAll() {
        lock.lock()
        recordsByKey.removeAll()
        lock.unlock()
    }
}

/// High-level V1.0 send lifecycle phases guaranteeing each send task enters SENDING at most once.
public enum OutgoingSendPhase: String, Equatable, Sendable {
    case idle = "IDLE"
    case translating = "TRANSLATING"
    case readyToSend = "READY_TO_SEND"
    case sending = "SENDING"
    case sent = "SENT"
    case failed = "FAILED"
}

/// Explicit state machine for outgoing auto-translate & single-send.
public enum OutgoingSendState: String, Equatable, Sendable {
    case idle = "IDLE"
    case interceptSend = "INTERCEPT_SEND"
    case readComposer = "READ_COMPOSER"
    case detectLanguage = "DETECT_LANGUAGE"
    case translating = "TRANSLATING"
    case readyToSend = "READY_TO_SEND"
    case replaceComposer = "REPLACE_COMPOSER"
    case nativeSend = "NATIVE_SEND"
    case confirmSent = "CONFIRM_SENT"
    case bindOriginalText = "BIND_ORIGINAL_TEXT"
    case done = "DONE"
    case failed = "FAILED"

    public var phase: OutgoingSendPhase {
        switch self {
        case .idle: return .idle
        case .interceptSend, .readComposer, .detectLanguage, .translating: return .translating
        case .readyToSend, .replaceComposer, .bindOriginalText: return .readyToSend
        case .nativeSend, .confirmSent: return .sending
        case .done: return .sent
        case .failed: return .failed
        }
    }

    public var isBusy: Bool {
        switch self {
        case .idle, .done, .failed:
            return false
        case .interceptSend, .readComposer, .detectLanguage, .translating, .readyToSend, .replaceComposer, .nativeSend, .confirmSent, .bindOriginalText:
            return true
        }
    }
}

/// Pure, unit-testable decision logic for outgoing Enter / Send-button interception.
public enum OutgoingSendDecision: Equatable, Sendable {
    case passThrough
    case swallowDuplicateWhileSending
    case interceptAndTranslate(draft: String, detectedSource: LanguageCode, targetLanguage: LanguageCode)
    case cancelStaleAndRetranslate(draft: String, detectedSource: LanguageCode, targetLanguage: LanguageCode)

    public static func evaluate(
        enabled: Bool,
        isWhatsAppFrontmost: Bool,
        isSyntheticEvent: Bool,
        isShiftOrModifierPressed: Bool,
        isIMEComposing: Bool = false,
        sendState: OutgoingSendState = .idle,
        isSendingLocked: Bool = false,
        activeTranslatingDraft: String? = nil,
        composerDraft: String?,
        targetLanguage: LanguageCode
    ) -> OutgoingSendDecision {
        guard enabled, isWhatsAppFrontmost, !isSyntheticEvent, !isShiftOrModifierPressed, !isIMEComposing else {
            return .passThrough
        }

        let trimmed = (composerDraft ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

        // If a previous request is still in TRANSLATING and the user modified the composer draft,
        // cancel the stale translation task and re-process the updated draft instead of sending stale text.
        if sendState == .translating,
           let activeDraft = activeTranslatingDraft?.trimmingCharacters(in: .whitespacesAndNewlines),
           !activeDraft.isEmpty,
           !trimmed.isEmpty,
           trimmed != activeDraft {
            let detection = OfflineLanguageDetector.detectWithConfidence(trimmed)
            guard detection.isTranslatable, let detected = detection.language else {
                return .passThrough
            }
            if detected == targetLanguage {
                return .passThrough
            }
            return .cancelStaleAndRetranslate(draft: trimmed, detectedSource: detected, targetLanguage: targetLanguage)
        }

        if isSendingLocked || sendState.isBusy {
            return .swallowDuplicateWhileSending
        }
        guard !trimmed.isEmpty else {
            return .passThrough
        }
        let detection = OfflineLanguageDetector.detectWithConfidence(trimmed)
        // Pure emoji / numbers / non-linguistic drafts pass straight through natively
        guard detection.isTranslatable, let detected = detection.language else {
            return .passThrough
        }
        // If user already typed in the target language (e.g. English), pass straight through with zero delay
        if detected == targetLanguage {
            return .passThrough
        }
        return .interceptAndTranslate(draft: trimmed, detectedSource: detected, targetLanguage: targetLanguage)
    }
}

/// Intercepts native WhatsApp send triggers (Return key without Shift, or clicking WhatsApp's Send button)
/// via a session CGEventTap strictly scoped to when WhatsApp Desktop is frontmost.
/// - Never interferes with other apps or Shift+Enter newlines.
/// - On non-target-language drafts, translates via Argos, verifies full composer replacement, and sends ONCE.
/// - On translation failure, preserves the original draft and NEVER sends.
public final class OutgoingAutoSendInterceptor: @unchecked Sendable {
    public static let syntheticEventTag: Int64 = 0x434C4E47 // "CLNG"
    private static let returnKeyCode: Int64 = 36
    private static let numpadEnterKeyCode: Int64 = 76
    private static let logger = Logger(subsystem: "com.chatlingo.macos", category: "AutoSend")

    private let inspector: WhatsAppInspector
    private let translationService: TranslationService
    private let draftRegistry: SentOriginalDraftRegistry
    private let settingsProvider: @Sendable () -> AppSettings

    private let stateLock = NSLock()
    private var _sendState: OutgoingSendState = .idle
    private var _activeSendTaskID: UUID?
    private var _activeDraftText: String?
    private var _activeTranslationTask: Task<Void, Never>?
    private var _enteredSendingTaskIDs: Set<UUID> = []
    private var _tapActive: Bool = false
    private var _statusMessage: String = "未启动"
    private var _cachedSendButtonFrame: CGRect = .zero
    private var _cachedComposerFrame: CGRect = .zero
    private var _cachedWindowFrame: CGRect = .zero
    private var _cachedConversationID: String?
    private var _cachedContactName: String?

    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?

    public var onError: (@Sendable (String) -> Void)?
    public var onComposerErrorToast: (@Sendable (String, CGRect) -> Void)?
    /// Fired when auto-send translation starts (message != nil) or finishes/cancels (message == nil) for lightweight status display.
    public var onComposerTranslatingStatus: (@Sendable (String?, CGRect) -> Void)?
    public var onStatusChanged: (@Sendable (Bool, String) -> Void)?
    /// Fired immediately after a single native send completes so the monitor runs a controlled incremental AX scan.
    public var onOutgoingSent: (@Sendable (String, UUID?) -> Void)?

    /// Updates cached send button, composer, and window bounds from the background monitor
    /// so leftMouseDown checks inside CGEventTap complete in <0.1ms without walking the AX tree.
    public func updateCachedSnapshot(_ snapshot: WhatsAppSnapshot) {
        stateLock.lock()
        _cachedSendButtonFrame = snapshot.sendButtonFrame
        _cachedComposerFrame = snapshot.composerFrame
        _cachedWindowFrame = snapshot.windowFrame
        _cachedConversationID = snapshot.conversationID
        _cachedContactName = snapshot.contactName
        stateLock.unlock()
    }

    public var currentSendState: OutgoingSendState {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _sendState
    }

    public var isTapActive: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _tapActive
    }

    public var statusMessage: String {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _statusMessage
    }

    public init(
        inspector: WhatsAppInspector,
        translationService: TranslationService,
        draftRegistry: SentOriginalDraftRegistry,
        settingsProvider: @escaping @Sendable () -> AppSettings
    ) {
        self.inspector = inspector
        self.translationService = translationService
        self.draftRegistry = draftRegistry
        self.settingsProvider = settingsProvider
    }

    public func start() {
        stop()

        let mask: CGEventMask = (1 << CGEventType.keyDown.rawValue) | (1 << CGEventType.leftMouseDown.rawValue)
        let refcon = Unmanaged.passUnretained(self).toOpaque()

        let callback: CGEventTapCallBack = { _, type, event, refcon in
            guard let refcon = refcon else {
                return Unmanaged.passUnretained(event)
            }
            let interceptor = Unmanaged<OutgoingAutoSendInterceptor>.fromOpaque(refcon).takeUnretainedValue()
            return interceptor.handleCGEvent(type: type, event: event)
        }

        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: callback,
            userInfo: refcon
        ) else {
            let msg = "无法启用自动翻译发送拦截（CGEventTap 创建失败）：请在「系统设置 → 隐私与安全性」同时授权 ChatLingo 的「辅助功能」与「输入监控（Input Monitoring）」。"
            setTapStatus(active: false, message: msg)
            Self.logger.warning("\(msg, privacy: .public)")
            return
        }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        eventTap = tap
        runLoopSource = source

        DispatchQueue.main.async {
            if let src = source {
                CFRunLoopAddSource(CFRunLoopGetMain(), src, .commonModes)
            }
            CGEvent.tapEnable(tap: tap, enable: true)
        }

        let okMsg = "自动翻译发送监听已就绪（仅在 WhatsApp 前台生效）"
        setTapStatus(active: true, message: okMsg)
        Self.logger.info("\(okMsg, privacy: .public)")
    }

    public func stop() {
        cancelActiveTranslationTask()
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
        }
        if let src = runLoopSource {
            DispatchQueue.main.async {
                CFRunLoopRemoveSource(CFRunLoopGetMain(), src, .commonModes)
            }
        }
        eventTap = nil
        runLoopSource = nil
        setSendingLocked(false)
        setTapStatus(active: false, message: "自动翻译发送监听已停止")
    }

    // MARK: - Event Handling

    private func handleCGEvent(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap = eventTap {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            return Unmanaged.passUnretained(event)
        }

        let settings = settingsProvider()
        guard settings.autoTranslateOutgoingEnabled else {
            return Unmanaged.passUnretained(event)
        }

        // Ignore our own synthetic single-send event
        let isSynthetic = event.getIntegerValueField(.eventSourceUserData) == Self.syntheticEventTag
        if isSynthetic {
            return Unmanaged.passUnretained(event)
        }

        // Strictly scoped to when WhatsApp Desktop is the frontmost application
        guard let wa = AccessibilityHelper.findRunningWhatsApp(),
              let front = NSWorkspace.shared.frontmostApplication,
              front.processIdentifier == wa.processIdentifier else {
            return Unmanaged.passUnretained(event)
        }

        var shouldCheckSend = false
        var isShiftOrMod = false

        if type == .keyDown {
            let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
            guard keyCode == Self.returnKeyCode || keyCode == Self.numpadEnterKeyCode else {
                return Unmanaged.passUnretained(event)
            }
            let flags = event.flags
            // Shift+Enter MUST remain newline; Cmd/Ctrl/Option+Enter also pass through untouched
            if flags.contains(.maskShift) || flags.contains(.maskCommand) || flags.contains(.maskControl) || flags.contains(.maskAlternate) {
                isShiftOrMod = true
            }
            shouldCheckSend = true
        } else if type == .leftMouseDown {
            let clickLoc = event.location
            stateLock.lock()
            let sendRect = _cachedSendButtonFrame
            let compRect = _cachedComposerFrame
            let winRect = _cachedWindowFrame
            stateLock.unlock()

            let hitCachedSend = sendRect.width > 4 && sendRect.height > 4 && sendRect.insetBy(dx: -8, dy: -8).contains(clickLoc)
            // Also detect clicks in WhatsApp's bottom-right Send button zone (when user typed fast before 1s poll updated sendRect)
            let sendZoneRect: CGRect
            if compRect.width > 40 && winRect.width > 200 {
                let zoneMinX = max(compRect.maxX - 10.0, winRect.maxX - 88.0)
                sendZoneRect = CGRect(
                    x: zoneMinX,
                    y: compRect.minY - 12.0,
                    width: max(winRect.maxX - zoneMinX, 64.0),
                    height: compRect.height + 24.0
                )
            } else {
                sendZoneRect = .zero
            }
            let hitSendZone = sendZoneRect.width > 10 && sendZoneRect.contains(clickLoc)

            if hitCachedSend || hitSendZone {
                shouldCheckSend = true
            } else {
                return Unmanaged.passUnretained(event)
            }
        }

        guard shouldCheckSend else {
            return Unmanaged.passUnretained(event)
        }

        let cachedComp = cachedComposerFrame()
        let imeComposing = (type == .keyDown) && Self.isChineseIMEComposing(waPID: wa.processIdentifier, composerFrame: cachedComp)

        // Fast-path (<2ms) composer read for Enter key; full snapshot for Send button click verification
        let draftText: String?
        let convID: String
        let composerFrame: CGRect
        if type == .keyDown {
            let fast = inspector.readFocusedComposerFast(waPID: wa.processIdentifier)
            if fast.isComposerFocused {
                draftText = fast.draft
                convID = cachedConversationID() ?? "unknown"
                composerFrame = cachedComp
            } else {
                let snap = inspector.captureSnapshot()
                draftText = snap.inputDraftText
                convID = snap.conversationID ?? (snap.contactName ?? "unknown")
                composerFrame = snap.composerFrame.width > 0 ? snap.composerFrame : cachedComp
            }
        } else {
            let snap = inspector.captureSnapshot()
            // For mouse clicks, confirm the click actually landed on WhatsApp's Send button (not emoji/attachment)
            if snap.sendButtonFrame.width > 4 && !snap.sendButtonFrame.insetBy(dx: -10, dy: -10).contains(event.location) {
                return Unmanaged.passUnretained(event)
            }
            draftText = snap.inputDraftText
            convID = snap.conversationID ?? (snap.contactName ?? "unknown")
            composerFrame = snap.composerFrame.width > 0 ? snap.composerFrame : cachedComp
        }

        let targetLang = settings.defaultOutgoingTargetLanguage
        let decision = OutgoingSendDecision.evaluate(
            enabled: settings.autoTranslateOutgoingEnabled,
            isWhatsAppFrontmost: true,
            isSyntheticEvent: false,
            isShiftOrModifierPressed: isShiftOrMod,
            isIMEComposing: imeComposing,
            sendState: currentSendState,
            activeTranslatingDraft: activeDraftSnapshot(),
            composerDraft: draftText,
            targetLanguage: targetLang
        )

        switch decision {
        case .passThrough:
            // Even when passing through directly (e.g. user directly typed English and pressed Enter),
            // trigger a controlled post-send incremental scan so the newly sent green bubble translates promptly.
            if !isShiftOrMod && !imeComposing && !(draftText ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                onOutgoingSent?(convID, nil)
            }
            return Unmanaged.passUnretained(event)
        case .swallowDuplicateWhileSending:
            Self.logger.info("Swallowed duplicate send trigger while state=\(self.currentSendState.rawValue, privacy: .public)")
            return nil
        case .cancelStaleAndRetranslate(let draft, let detectedSource, let targetLanguage):
            Self.logger.info("Composer modified during TRANSLATING — cancelling stale task and re-translating updated draft (len=\(draft.count))")
            cancelActiveTranslationTask()
            startAutoTranslateSendTask(
                triggerKind: (type == .keyDown) ? "Enter" : "SendButton",
                waPID: wa.processIdentifier,
                conversationID: convID,
                composerFrame: composerFrame,
                draft: draft,
                detectedSource: detectedSource,
                targetLanguage: targetLanguage
            )
            return nil
        case .interceptAndTranslate(let draft, let detectedSource, let targetLanguage):
            startAutoTranslateSendTask(
                triggerKind: (type == .keyDown) ? "Enter" : "SendButton",
                waPID: wa.processIdentifier,
                conversationID: convID,
                composerFrame: composerFrame,
                draft: draft,
                detectedSource: detectedSource,
                targetLanguage: targetLanguage
            )
            // Swallow original Return / Send-button event so original Chinese is NEVER sent before translation
            return nil
        }
    }

    private func startAutoTranslateSendTask(
        triggerKind: String,
        waPID: pid_t,
        conversationID: String,
        composerFrame: CGRect,
        draft: String,
        detectedSource: LanguageCode,
        targetLanguage: LanguageCode
    ) {
        let taskID = UUID()
        transitionSendState(to: .interceptSend, taskID: taskID, draft: draft)
        transitionSendState(to: .readComposer, taskID: taskID, draft: draft)
        transitionSendState(to: .detectLanguage, taskID: taskID, draft: draft)
        transitionSendState(to: .translating, taskID: taskID, draft: draft)
        Self.logger.info("Intercepted WhatsApp \(triggerKind, privacy: .public) task=\(taskID.uuidString.prefix(8), privacy: .public) state=IDLE->TRANSLATING (conv=\(conversationID.prefix(10), privacy: .public), \(detectedSource.rawValue, privacy: .public)->\(targetLanguage.rawValue, privacy: .public), len=\(draft.count))")

        onComposerTranslatingStatus?("正在翻译为\(targetLanguage.shortLabel)…", composerFrame)

        let task = Task<Void, Never> { [weak self] in
            guard let self = self else { return }
            await self.executeTranslateAndSingleSend(
                taskID: taskID,
                waPID: waPID,
                conversationID: conversationID,
                composerFrame: composerFrame,
                originalDraft: draft,
                sourceLanguage: detectedSource,
                targetLanguage: targetLanguage
            )
        }
        setActiveTranslationTask(task)
    }

    private func executeTranslateAndSingleSend(
        taskID: UUID,
        waPID: pid_t,
        conversationID: String,
        composerFrame: CGRect,
        originalDraft: String,
        sourceLanguage: LanguageCode,
        targetLanguage: LanguageCode
    ) async {
        do {
            let settings = settingsProvider()
            let recentHistory = translationService.coordinator.recentMessages(for: conversationID)
            let context = TranslationContextBuilder.build(
                currentMessageID: nil,
                currentDirection: .outgoing,
                currentSenderName: nil,
                recentConversationMessages: recentHistory,
                maxMessages: settings.translationSettings.clampedContextMessages,
                style: settings.translationSettings.translationStyle,
                customGlossary: settings.translationSettings.customGlossary
            )

            let request = TranslationRequest(
                requestID: taskID,
                messageID: nil,
                conversationID: conversationID,
                sourceText: originalDraft,
                sourceLanguage: sourceLanguage,
                targetLanguage: targetLanguage,
                direction: .outgoing,
                context: context,
                translationMode: settings.offlineMode ? .offlineOnly : .onlineFirst
            )

            let result = try await translationService.translate(request: request)

            // Idempotency & cancellation check: ensure this task still owns the active send state
            guard !Task.isCancelled, isCurrentTask(taskID) else {
                onComposerTranslatingStatus?(nil, composerFrame)
                return
            }

            // V1.0 Safety: Verify user did NOT switch conversation or edit composer while waiting for AI translation!
            if let liveConv = cachedConversationID(), !liveConv.isEmpty, liveConv != conversationID {
                onComposerTranslatingStatus?(nil, composerFrame)
                transitionSendState(to: .idle, taskID: nil, draft: nil)
                Self.logger.info("Aborted auto-send task=\(taskID.uuidString.prefix(8), privacy: .public): conversation switched mid-translation")
                return
            }
            if let liveDraft = inspector.readCurrentComposerDraft(waPID: waPID)?.trimmingCharacters(in: .whitespacesAndNewlines),
               liveDraft != originalDraft.trimmingCharacters(in: .whitespacesAndNewlines) {
                onComposerTranslatingStatus?(nil, composerFrame)
                transitionSendState(to: .idle, taskID: nil, draft: nil)
                Self.logger.info("Aborted auto-send task=\(taskID.uuidString.prefix(8), privacy: .public): composer text modified mid-translation")
                return
            }

            // Pre-send completeness check — NEVER send partial, truncated, or altered translation
            if case .incomplete(let reason) = TranslationCompletenessValidator.validateBeforeSend(originalDraft: originalDraft, result: result) {
                onComposerTranslatingStatus?(nil, composerFrame)
                transitionSendState(to: .failed, taskID: taskID, draft: nil)
                let err = "译文不完整（\(reason)），已拦截发送并保留原始中文草稿"
                Self.logger.error("AutoSendDiag task=\(taskID.uuidString.prefix(8), privacy: .public) originalTextLength=\(originalDraft.count) translationOutputLength=\(result.translatedText.count) sentenceCount=\(result.sentenceCount) translatedSentenceCount=\(result.translatedSentenceCount) status=blocked_incomplete")
                onError?(err)
                onComposerErrorToast?(err, composerFrame)
                scheduleResetToIdle(taskID: taskID, delayNs: 300_000_000)
                return
            }

            Self.logger.notice("AutoSendDiag task=\(taskID.uuidString.prefix(8), privacy: .public) originalTextLength=\(originalDraft.count) translationInputLength=\(result.sourceText.count) translationOutputLength=\(result.translatedText.count) originalLanguage=\(result.sourceLanguage.rawValue, privacy: .public) targetLanguage=\(result.targetLanguage.rawValue, privacy: .public) translationEngine=\(result.providerID, privacy: .public) model=\(result.modelID, privacy: .public) fallback=\(result.isFallback) translationStatus=complete")
            transitionSendState(to: .readyToSend, taskID: taskID, draft: originalDraft)
            transitionSendState(to: .replaceComposer, taskID: taskID, draft: originalDraft)

            // Replace ENTIRE composer text and verify AX readback before sending
            let replaced = inspector.replaceFullComposerText(result.translatedText)
            guard replaced else {
                onComposerTranslatingStatus?(nil, composerFrame)
                transitionSendState(to: .failed, taskID: taskID, draft: nil)
                // Restore original Chinese draft if composer was partially altered
                _ = inspector.replaceFullComposerText(originalDraft)
                let err = "译文写入输入框失败，已保留原始中文且未发送"
                Self.logger.error("\(err, privacy: .public)")
                onError?(err)
                onComposerErrorToast?(err, composerFrame)
                scheduleResetToIdle(taskID: taskID, delayNs: 300_000_000)
                return
            }

            // Retain original draft & sendTaskID BEFORE native send so outgoing monitor correlates it as "原文" immediately
            transitionSendState(to: .bindOriginalText, taskID: taskID, draft: originalDraft)
            draftRegistry.record(SentOriginalDraftRecord(
                sendTaskID: taskID,
                conversationID: conversationID,
                sentText: result.translatedText,
                originalDraft: originalDraft,
                sourceLanguage: result.sourceLanguage,
                targetLanguage: result.targetLanguage
            ))

            // Single-entry SENDING guard: one send task can enter SENDING at most ONCE
            guard claimSingleSendExecution(taskID: taskID) else {
                Self.logger.warning("Prevented duplicate SENDING entry for task=\(taskID.uuidString.prefix(8), privacy: .public)")
                return
            }

            // Brief settle pause, then dispatch EXACTLY ONE native Return
            transitionSendState(to: .nativeSend, taskID: taskID, draft: nil)
            onComposerTranslatingStatus?(nil, composerFrame)
            try? await Task.sleep(nanoseconds: 80_000_000)
            postSingleSyntheticReturn()

            // Confirm composer cleared (message sent)
            transitionSendState(to: .confirmSent, taskID: taskID, draft: nil)
            for _ in 0..<4 {
                try? await Task.sleep(nanoseconds: 80_000_000)
                let remaining = (inspector.readCurrentComposerDraft(waPID: waPID) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if remaining.isEmpty { break }
            }

            transitionSendState(to: .done, taskID: taskID, draft: nil)
            onOutgoingSent?(conversationID, taskID)
            Self.logger.info("Auto-translated and sent task=\(taskID.uuidString.prefix(8), privacy: .public) state=SENT (conv=\(conversationID.prefix(10), privacy: .public), \(result.sourceLanguage.rawValue, privacy: .public)->\(result.targetLanguage.rawValue, privacy: .public), provider=\(result.providerID, privacy: .public), latency=\(result.latencyMs)ms)")
            scheduleResetToIdle(taskID: taskID, delayNs: 300_000_000)
        } catch {
            guard !Task.isCancelled, isCurrentTask(taskID) else {
                onComposerTranslatingStatus?(nil, composerFrame)
                return
            }
            // Translation failed: TRANSLATING -> FAILED -> preserve original draft, NEVER auto-send
            onComposerTranslatingStatus?(nil, composerFrame)
            transitionSendState(to: .failed, taskID: taskID, draft: nil)
            let reason = "翻译失败（已保留原文，未发送）：\(error.localizedDescription)"
            Self.logger.error("\(reason, privacy: .public)")
            onError?(reason)
            onComposerErrorToast?(reason, composerFrame)
            scheduleResetToIdle(taskID: taskID, delayNs: 300_000_000)
        }
    }

    private func scheduleResetToIdle(taskID: UUID, delayNs: UInt64) {
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: delayNs)
            guard let self = self, self.isCurrentTask(taskID) else { return }
            self.transitionSendState(to: .idle, taskID: nil)
        }
    }

    /// Detects active macOS Chinese IME composition (marked text or active candidate bar near the composer).
    /// IMPORTANT: Never matches permanent floating IME status widgets (e.g. Sogou's corner panda bar)!
    private static func isChineseIMEComposing(waPID: pid_t, composerFrame: CGRect) -> Bool {
        // 1. Primary signal: AXMarkedTextRange on WhatsApp's focused composer element (length > 0 while composing)
        let appElem = AXUIElementCreateApplication(waPID)
        var focusedRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(appElem, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
           let focused = focusedRef {
            let focusedElem = focused as! AXUIElement
            var markedRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(focusedElem, "AXMarkedTextRange" as CFString, &markedRef) == .success,
               let markedVal = markedRef,
               CFGetTypeID(markedVal) == AXValueGetTypeID() {
                var range = CFRange(location: 0, length: 0)
                if AXValueGetValue(markedVal as! AXValue, .cfRange, &range), range.length > 0 {
                    return true
                }
            }
        }

        // 2. Fallback: Only match an active horizontal IME candidate bar positioned near WhatsApp's composer
        //    (explicitly excludes small floating status widgets like Sogou's corner icon!)
        guard composerFrame.width > 40 else { return false }
        if let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] {
            let imeOwners = ["SCIM", "TCIM", "Sogou", "WeType", "Rime", "Squirrel", "BaiduIM", "InputMethod"]
            for info in list {
                let layer = info[kCGWindowLayer as String] as? Int ?? 0
                guard layer >= 18 else { continue }
                let owner = info[kCGWindowOwnerName as String] as? String ?? ""
                guard imeOwners.contains(where: { owner.localizedCaseInsensitiveContains($0) }) else { continue }
                guard let bounds = info[kCGWindowBounds as String] as? [String: Any],
                      let x = bounds["X"] as? Double, let y = bounds["Y"] as? Double,
                      let w = bounds["Width"] as? Double, let h = bounds["Height"] as? Double else { continue }
                // Candidate bar must be wide & horizontal (w > 160, w > h * 1.8) AND close to WhatsApp's composer
                let isCandidateBarShape = w > 160.0 && h >= 22.0 && h <= 140.0 && w > h * 1.8
                let nearComposerX = x >= Double(composerFrame.minX - 120.0) && x <= Double(composerFrame.maxX + 120.0)
                let nearComposerY = abs(y - Double(composerFrame.minY)) < 220.0
                if isCandidateBarShape && nearComposerX && nearComposerY {
                    return true
                }
            }
        }
        return false
    }

    private func postSingleSyntheticReturn() {
        let src = CGEventSource(stateID: .hidSystemState)
        if let down = CGEvent(keyboardEventSource: src, virtualKey: CGKeyCode(Self.returnKeyCode), keyDown: true) {
            down.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventTag)
            down.post(tap: .cgSessionEventTap)
        }
        if let up = CGEvent(keyboardEventSource: src, virtualKey: CGKeyCode(Self.returnKeyCode), keyDown: false) {
            up.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventTag)
            up.post(tap: .cgSessionEventTap)
        }
    }

    private func transitionSendState(to newState: OutgoingSendState, taskID: UUID?, draft: String? = nil) {
        stateLock.withLock {
            _sendState = newState
            _activeSendTaskID = taskID
            if newState == .idle || newState == .done || newState == .failed {
                _activeDraftText = nil
                _activeTranslationTask = nil
            } else if let draft = draft {
                _activeDraftText = draft
            }
        }
    }

    private func setActiveTranslationTask(_ task: Task<Void, Never>) {
        stateLock.withLock {
            _activeTranslationTask = task
        }
    }

    private func cancelActiveTranslationTask() {
        let taskToCancel: Task<Void, Never>? = stateLock.withLock {
            let t = _activeTranslationTask
            _activeTranslationTask = nil
            _activeDraftText = nil
            _activeSendTaskID = nil
            _sendState = .idle
            return t
        }
        taskToCancel?.cancel()
    }

    private func activeDraftSnapshot() -> String? {
        stateLock.withLock { _activeDraftText }
    }

    /// Guarantees a given sendTaskID can enter SENDING at most ONCE (idempotency guard).
    public func claimSingleSendExecution(taskID: UUID) -> Bool {
        stateLock.withLock {
            guard _activeSendTaskID == taskID else { return false }
            if _enteredSendingTaskIDs.contains(taskID) {
                return false
            }
            _enteredSendingTaskIDs.insert(taskID)
            if _enteredSendingTaskIDs.count > 128 {
                _enteredSendingTaskIDs.removeAll()
                _enteredSendingTaskIDs.insert(taskID)
            }
            return true
        }
    }

    private func isCurrentTask(_ taskID: UUID) -> Bool {
        stateLock.withLock { _activeSendTaskID == taskID }
    }

    private func cachedComposerFrame() -> CGRect {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _cachedComposerFrame
    }

    private func cachedConversationID() -> String? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _cachedConversationID ?? _cachedContactName
    }

    private func setSendingLocked(_ locked: Bool) {
        transitionSendState(to: locked ? .nativeSend : .idle, taskID: nil)
    }

    private func setTapStatus(active: Bool, message: String) {
        stateLock.lock()
        _tapActive = active
        _statusMessage = message
        stateLock.unlock()
        onStatusChanged?(active, message)
    }
}
