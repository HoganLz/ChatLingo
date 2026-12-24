import Foundation
import AppKit
import ApplicationServices
import os
import ChatLingoShared

/// Pure, unit-testable translation filter implementing P0 (language filtering) and P5 (role separation).
public enum MessageTranslationPolicy {
    public enum Decision: Equatable, Sendable {
        case skip(reason: String)
        case translate(role: TranslationRole, source: LanguageCode, target: LanguageCode, badge: String?)
    }

    public static func decideIncoming(
        text: String,
        settings: AppSettings,
        detectedResult: LanguageDetectionResult? = nil
    ) -> Decision {
        let det = detectedResult ?? OfflineLanguageDetector.detectWithConfidence(text)
        guard det.isTranslatable else {
            return .skip(reason: "non_translatable")
        }
        let effectiveSource: LanguageCode
        if settings.autoDetectLanguage {
            guard let lang = det.language, det.confidence >= 0.50 else {
                return .skip(reason: "low_confidence")
            }
            effectiveSource = lang
        } else {
            effectiveSource = settings.manualSourceLanguage
        }
        // P0: If original language already matches configured incoming target language (e.g. zh-CN), skip completely!
        if effectiveSource == settings.incomingTargetLanguage {
            return .skip(reason: "already_target_language")
        }
        return .translate(
            role: .incomingTranslation,
            source: effectiveSource,
            target: settings.incomingTargetLanguage,
            badge: nil
        )
    }

    /// Outgoing messages already sent into WhatsApp (V0.6 P1 & P5):
    /// - Auto-sent Chinese->English drafts matched in SentOriginalDraftRegistry show "原文" directly without calling the engine.
    /// - Directly sent English (or other foreign) outgoing messages translate EN -> incomingTargetLanguage (e.g. zh-CN)
    ///   with badge "参考译文 · EN → 中文".
    /// - Directly sent Chinese (when incomingTargetLanguage is zh-CN) is skipped (never Chinese -> Chinese).
    public static func decideOutgoingAfterSend(
        text: String,
        settings: AppSettings,
        detectedResult: LanguageDetectionResult? = nil
    ) -> Decision {
        let det = detectedResult ?? OfflineLanguageDetector.detectWithConfidence(text)
        guard det.isTranslatable, let lang = det.language, det.confidence >= 0.50 else {
            return .skip(reason: "non_translatable_or_low_confidence")
        }
        // Never translate into the same language (e.g. zh-CN -> zh-CN)
        if lang == settings.incomingTargetLanguage {
            return .skip(reason: "already_target_language")
        }
        return .translate(
            role: .outgoingReferenceTranslation,
            source: lang,
            target: settings.incomingTargetLanguage,
            badge: "参考译文 · \(lang.shortLabel) → \(settings.incomingTargetLanguage.shortLabel)"
        )
    }
}

/// Unified pipeline managing lifecycle & deduplication of BOTH incoming and outgoing WhatsApp messages (V0.6 P0).
public final class MessageTranslationPipeline: @unchecked Sendable {
    private let lock = NSLock()
    private var recordsByConversation: [String: [String: ManagedChatMessage]] = [:]

    public init() {}

    @discardableResult
    public func upsert(_ message: ManagedChatMessage) -> ManagedChatMessage {
        lock.lock()
        var conv = recordsByConversation[message.conversationID] ?? [:]
        conv[message.messageID] = message
        recordsByConversation[message.conversationID] = conv
        lock.unlock()
        return message
    }

    public func record(conversationID: String, messageID: String) -> ManagedChatMessage? {
        lock.lock()
        defer { lock.unlock() }
        return recordsByConversation[conversationID]?[messageID]
    }

    public func updateStatus(
        conversationID: String,
        messageID: String,
        status: MessageTranslationStatus,
        originalLanguage: LanguageCode? = nil,
        translatedText: String? = nil,
        translationLanguage: LanguageCode? = nil,
        sendTaskID: UUID? = nil
    ) {
        lock.lock()
        defer { lock.unlock() }
        guard var msg = recordsByConversation[conversationID]?[messageID] else { return }
        msg.translationStatus = status
        if let ol = originalLanguage { msg.originalLanguage = ol }
        if let tt = translatedText { msg.translatedText = tt }
        if let tl = translationLanguage { msg.translationLanguage = tl }
        if let sid = sendTaskID { msg.sendTaskID = sid }
        recordsByConversation[conversationID]?[messageID] = msg
    }

    public func clearConversation(_ conversationID: String) {
        lock.lock()
        recordsByConversation.removeValue(forKey: conversationID)
        lock.unlock()
    }
}

/// Monitors the active WhatsApp chat window for newly received incoming messages,
/// deduplicates messages across scrolls/contact switches, and triggers automatic translation.
/// Safety: Only verified `.incoming` messages trigger auto-translation; `.outgoing` and `.unknown`
/// messages are preserved for diagnostics and never misclassified.
public final class IncomingMessageMonitor: @unchecked Sendable {
    private static let logger = Logger(subsystem: "com.chatlingo.macos", category: "IncomingMonitor")
    public struct StateUpdate: Sendable {
        public let isWhatsAppRunning: Bool
        public let isAccessibilityTrusted: Bool
        public let currentContact: String?
        public let directionReliable: Bool
        public let autoTranslateDegraded: Bool
        public let statusMessage: String
    }

    private let inspector: WhatsAppInspector
    private let translationService: TranslationService
    private let sqliteStore: SQLiteStore
    private let draftRegistry: SentOriginalDraftRegistry
    public let pipeline = MessageTranslationPipeline()
    private let settingsProvider: @Sendable () -> AppSettings

    private let workQueue = DispatchQueue(label: "com.chatlingo.incoming.monitor", qos: .userInitiated)
    private var pollTimer: DispatchSourceTimer?
    private var layoutTrackTimer: DispatchSourceTimer?
    private var pendingRefreshWorkItem: DispatchWorkItem?
    private var axObserver: AXObserver?
    private var observedPID: pid_t = 0
    private var workspaceObservers: [NSObjectProtocol] = []

    /// Strict conversation isolation state (protected by generationLock).
    private let generationLock = NSLock()
    private var _activeConversationID: String?
    private var _conversationGeneration: UInt64 = 0
    private var _inFlightTasks: [String: Task<Void, Never>] = [:]

    /// Tracks already-seen message fingerprints per conversationID to prevent re-translating history or scroll events.
    private var seenFingerprintsByConversation: [String: Set<String>] = [:]
    /// Latest observed messageIDs per conversation so async completions verify the message still exists.
    private var latestMessageIDsByConversation: [String: Set<String>] = [:]
    /// Bounded retry counter for messages whose direction is temporarily `.unknown` while WhatsApp finishes animating a new bubble.
    private var unknownDirectionRetries: [String: Int] = [:]
    private var initializedConversations: Set<String> = []
    private var lastContactName: String?
    /// Lightweight geometry signature to coalesce unchanged 180ms layout polls and duplicate AX notifications.
    private var lastLayoutSignature: String = ""
    /// 自动重试暂时失败的消息，避免持续失败时频繁请求在线服务。
    private var retryAfterByMessage: [String: Date] = [:]
    private var translationFailureCounts: [String: Int] = [:]

    public var onTranslationProduced: (@Sendable (TranslationDisplayItem) -> Void)?
    /// Fired when a conversation switch occurs so the overlay immediately hides old cards & bumps generation.
    public var onConversationSwitched: (@Sendable (String?, UInt64) -> Void)?
    /// Fired when a verified WhatsApp message (incoming or outgoing) produces an inline overlay card.
    public var onInlineTranslationProduced: (@Sendable (TranslationDisplayItem, String, UInt64) -> Void)?
    /// Fired on throttled AX layout/scroll/move/resize events to reposition inline below-message translation overlays.
    public var onLayoutUpdated: (@Sendable (WhatsAppSnapshot, Bool, String) -> Void)?
    /// Fired whenever a snapshot updates so OutgoingAutoSendInterceptor can cache sendButtonFrame without slow AX walks in CGEventTap.
    public var onSnapshotCached: (@Sendable (WhatsAppSnapshot) -> Void)?
    /// Optional predicate indicating whether active inline translations exist (enables 180ms scroll-tracking fallback).
    public var hasActiveInlineOverlaysProvider: (@Sendable () -> Bool)?
    public var onStateChanged: (@Sendable (StateUpdate) -> Void)?
    public var onError: (@Sendable (String) -> Void)?

    public init(
        inspector: WhatsAppInspector,
        translationService: TranslationService,
        sqliteStore: SQLiteStore,
        draftRegistry: SentOriginalDraftRegistry = SentOriginalDraftRegistry(),
        settingsProvider: @escaping @Sendable () -> AppSettings
    ) {
        self.inspector = inspector
        self.translationService = translationService
        self.sqliteStore = sqliteStore
        self.draftRegistry = draftRegistry
        self.settingsProvider = settingsProvider
    }

    /// Returns the current conversation generation (monotonically incremented on every conversation switch).
    public func currentGeneration() -> UInt64 {
        generationLock.lock()
        defer { generationLock.unlock() }
        return _conversationGeneration
    }

    /// Switches active conversation: increments generation, cancels ALL in-flight tasks for the old conversation,
    /// releases cancelled keys from `seenFingerprintsByConversation` so returning to the old chat translates them,
    /// and notifies the overlay to hide old cards immediately.
    @discardableResult
    public func handleConversationSwitchIfNeeded(_ newConversationID: String?) -> UInt64 {
        generationLock.lock()
        if _activeConversationID == newConversationID {
            let gen = _conversationGeneration
            generationLock.unlock()
            return gen
        }
        let oldConv = _activeConversationID
        _activeConversationID = newConversationID
        _conversationGeneration += 1
        let newGen = _conversationGeneration
        let cancelledKeys = Array(_inFlightTasks.keys)
        let tasksToCancel = Array(_inFlightTasks.values)
        _inFlightTasks.removeAll()
        if let old = oldConv, !cancelledKeys.isEmpty {
            var seen = seenFingerprintsByConversation[old] ?? []
            for key in cancelledKeys {
                seen.remove(key)
            }
            seenFingerprintsByConversation[old] = seen
            for key in cancelledKeys {
                let parts = key.components(separatedBy: "::")
                if parts.count >= 2 {
                    pipeline.updateStatus(conversationID: old, messageID: parts[1], status: .failed)
                }
            }
        }
        generationLock.unlock()

        for task in tasksToCancel {
            task.cancel()
        }
        Self.logger.info("Switched conversation \(oldConv ?? "none", privacy: .public) -> \(newConversationID ?? "none", privacy: .public) (gen=\(newGen), cancelledTasks=\(tasksToCancel.count))")
        lastLayoutSignature = ""
        onConversationSwitched?(newConversationID, newGen)
        return newGen
    }

    public func start() {
        stop()
        attachWorkspaceObservers()
        let timer = DispatchSource.makeTimerSource(queue: workQueue)
        timer.schedule(deadline: .now() + 0.3, repeating: .milliseconds(1000), leeway: .milliseconds(150))
        timer.setEventHandler { [weak self] in
            self?.pollOnce(trigger: "poll_1s")
        }
        pollTimer = timer
        timer.resume()

        // Lightweight 180ms scroll/move fallback tracker: active ONLY when WhatsApp is visible & inline translations exist
        // (Mac Catalyst UIScrollView does not reliably emit app-level AXObserver scroll notifications).
        let trackTimer = DispatchSource.makeTimerSource(queue: workQueue)
        trackTimer.schedule(deadline: .now() + 0.5, repeating: .milliseconds(180), leeway: .milliseconds(40))
        trackTimer.setEventHandler { [weak self] in
            self?.pollLayoutOnlyIfNeeded()
        }
        layoutTrackTimer = trackTimer
        trackTimer.resume()
    }

    public func stop() {
        pollTimer?.cancel()
        pollTimer = nil
        layoutTrackTimer?.cancel()
        layoutTrackTimer = nil
        pendingRefreshWorkItem?.cancel()
        pendingRefreshWorkItem = nil
        detachWorkspaceObservers()
        detachAXObserver()
    }

    /// Triggers a controlled, bounded incremental AX scan burst after an outgoing send so newly rendered
    /// green outgoing bubbles are detected promptly even when WhatsApp does not emit an AXObserver notification.
    public func schedulePostSendIncrementalScan(conversationID: String, sendTaskID: UUID?) {
        let delaysMs = [250, 750, 1500]
        for delay in delaysMs {
            workQueue.asyncAfter(deadline: .now() + .milliseconds(delay)) { [weak self] in
                guard let self = self else { return }
                let active = self.activeConversationIDSnapshot()
                guard active == nil || active == conversationID else { return }
                self.pollOnce(trigger: "post_send_\(delay)ms")
            }
        }
    }

    private func activeConversationIDSnapshot() -> String? {
        generationLock.lock()
        defer { generationLock.unlock() }
        return _activeConversationID
    }

    /// Coalesces rapid AX move/resize/scroll events with an 80ms throttle to keep tracking smooth and CPU-light.
    private func scheduleThrottledRefresh(trigger: String) {
        workQueue.async { [weak self] in
            guard let self = self else { return }
            self.pendingRefreshWorkItem?.cancel()
            let item = DispatchWorkItem { [weak self] in
                self?.pollOnce(trigger: trigger)
            }
            self.pendingRefreshWorkItem = item
            self.workQueue.asyncAfter(deadline: .now() + .milliseconds(80), execute: item)
        }
    }

    private func isWhatsAppFrontmostOrChatLingo(_ waPID: pid_t) -> Bool {
        guard let front = NSWorkspace.shared.frontmostApplication else { return false }
        return front.processIdentifier == waPID || front.processIdentifier == ProcessInfo.processInfo.processIdentifier
    }

    /// Builds a 2pt-quantized geometry signature so unchanged 180ms polls and duplicate AX notifications are coalesced.
    public static func layoutSignature(for snapshot: WhatsAppSnapshot, isVisible: Bool) -> String {
        let conv = snapshot.conversationID ?? snapshot.contactName ?? ""
        let vp = snapshot.messagesViewportFrame
        let q: (CGFloat) -> Int = { Int(($0 / 2.0).rounded()) }
        var parts: [String] = [
            isVisible ? "1" : "0",
            conv,
            "\(q(vp.origin.x)),\(q(vp.origin.y)),\(q(vp.width)),\(q(vp.height))"
        ]
        parts.reserveCapacity(snapshot.messages.count + 3)
        for msg in snapshot.messages {
            let f = msg.axFrame
            parts.append("\(msg.fingerprint):\(q(f.origin.x)),\(q(f.origin.y)),\(q(f.width)),\(q(f.height))")
        }
        // 图片等非文字气泡也影响译文避让，位置变化时必须重新布局。
        for f in snapshot.messageBubbleFrames {
            parts.append("bubble:\(q(f.origin.x)),\(q(f.origin.y)),\(q(f.width)),\(q(f.height))")
        }
        return parts.joined(separator: "|")
    }

    /// Fast layout-only refresh for smooth scroll/drag tracking when inline overlays are active.
    /// Emits `onLayoutUpdated` ONLY when visibility, conversation, viewport, or message frames actually changed.
    private func pollLayoutOnlyIfNeeded() {
        guard hasActiveInlineOverlaysProvider?() == true else { return }
        guard let wa = AccessibilityHelper.findRunningWhatsApp(),
              let waApp = NSRunningApplication(processIdentifier: wa.processIdentifier),
              !waApp.isHidden else {
            return
        }
        let snapshot = inspector.captureSnapshot()
        let isVisible = isWhatsAppFrontmostOrChatLingo(wa.processIdentifier) && snapshot.windowFrame.width > 0
        let sig = Self.layoutSignature(for: snapshot, isVisible: isVisible)
        guard sig != lastLayoutSignature else { return }
        lastLayoutSignature = sig
        onLayoutUpdated?(snapshot, isVisible, "scroll_geometry_changed")
    }

    private func attachWorkspaceObservers() {
        let nc = NSWorkspace.shared.notificationCenter
        let names: [NSNotification.Name] = [
            NSWorkspace.didActivateApplicationNotification,
            NSWorkspace.didHideApplicationNotification,
            NSWorkspace.didUnhideApplicationNotification
        ]
        for name in names {
            let token = nc.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
                self?.scheduleThrottledRefresh(trigger: "workspace_\(name.rawValue)")
            }
            workspaceObservers.append(token)
        }
    }

    private func detachWorkspaceObservers() {
        let nc = NSWorkspace.shared.notificationCenter
        for token in workspaceObservers {
            nc.removeObserver(token)
        }
        workspaceObservers.removeAll()
    }

    /// Manually translates arbitrary selected/pasted text (auto-detects direction: EN→ZH, ZH→EN).
    public func translateManualIncoming(text: String, contactName: String?) async {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let settings = settingsProvider()
        let contact = (contactName?.isEmpty == false) ? contactName! : (lastContactName ?? "手动翻译")

        let detectedSource = settings.autoDetectLanguage
            ? (OfflineLanguageDetector.detect(trimmed) ?? settings.manualSourceLanguage)
            : settings.manualSourceLanguage

        // Smart bidirectional target selection for manual translation:
        //   - Foreign text (e.g. EN) -> incomingTargetLanguage (default zh-CN)
        //   - Chinese text (zh-CN) -> defaultOutgoingTargetLanguage (default en) when incomingTargetLanguage is zh-CN
        let targetLang: LanguageCode
        if detectedSource == settings.incomingTargetLanguage {
            if detectedSource == .zhCN {
                targetLang = settings.defaultOutgoingTargetLanguage
            } else {
                onError?(TranslationError.sameLanguage(detectedSource).localizedDescription)
                return
            }
        } else {
            targetLang = settings.incomingTargetLanguage
        }

        do {
            let result = try await translationService.translate(
                text: trimmed,
                sourceLanguage: detectedSource,
                targetLanguage: targetLang
            )
            // Remember contact's primary foreign language for outgoing replies
            if result.sourceLanguage != .zhCN {
                sqliteStore.setPreferredLanguage(result.sourceLanguage, forContact: contact)
            }
            let item = TranslationDisplayItem(
                contactName: contact,
                sourceText: result.sourceText,
                translatedText: result.translatedText,
                sourceLanguage: result.sourceLanguage,
                targetLanguage: result.targetLanguage,
                providerName: result.providerName,
                direction: .incoming
            )
            sqliteStore.saveHistoryItem(item, historyEnabled: settings.saveHistoryEnabled)
            onTranslationProduced?(item)
        } catch {
            onError?(error.localizedDescription)
        }
    }

    /// Core deduplication and filtering logic for incoming messages (exposed for unit tests).
    public func processSnapshotMessages(
        contactName: String,
        messages: [WhatsAppMessage],
        directionReliable: Bool
    ) -> [WhatsAppMessage] {
        return processBidirectionalSnapshotMessages(
            conversationID: contactName,
            contactName: contactName,
            messages: messages,
            directionReliable: directionReliable,
            includeOutgoing: false,
            seedInitialAsSeen: true
        )
    }

    /// Returns true only when text contains at least one letter (Latin, CJK, Sinhala, Tamil, etc.)
    /// so pure punctuation/emoji bubbles like "?", "???", "😯" are skipped without wasting engine calls.
    public static func isTranslatableText(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        return trimmed.unicodeScalars.contains { CharacterSet.letters.contains($0) }
    }

    /// Bidirectional deduplication and filtering scoped strictly by conversationID.
    /// - When `seedInitialAsSeen == false` (live V0.3 mode), newly opened/switched conversations immediately
    ///   enqueue currently visible messages (newest first, capped at `maxInitialBatch`) instead of leaving the screen blank.
    public func processBidirectionalSnapshotMessages(
        conversationID: String,
        contactName: String,
        messages: [WhatsAppMessage],
        directionReliable: Bool,
        includeOutgoing: Bool = true,
        seedInitialAsSeen: Bool = false,
        viewportFrame: CGRect = .zero,
        maxInitialBatch: Int = 8
    ) -> [WhatsAppMessage] {
        lastContactName = contactName

        // Safety gate: if direction cannot be reliably distinguished, never auto-translate
        guard directionReliable else {
            return []
        }

        let isFirstObservation = !initializedConversations.contains(conversationID)
        if isFirstObservation {
            initializedConversations.insert(conversationID)
            if seedInitialAsSeen {
                var seen = seenFingerprintsByConversation[conversationID] ?? []
                for msg in messages {
                    seen.insert(msg.compositeKey)
                }
                seenFingerprintsByConversation[conversationID] = seen
                return []
            }
        }

        var seen = seenFingerprintsByConversation[conversationID] ?? []
        var candidates: [WhatsAppMessage] = []

        for msg in messages {
            if seen.contains(msg.compositeKey) { continue }
            if let retryAfter = retryAfterByMessage[msg.compositeKey], retryAfter > Date() { continue }
            guard Self.isTranslatableText(msg.text) else {
                seen.insert(msg.compositeKey)
                continue
            }
            if viewportFrame.width > 120 && viewportFrame.height > 40 && msg.axFrame.width > 4 && msg.axFrame.height > 4 {
                let inter = msg.axFrame.intersection(viewportFrame)
                if inter.isNull || inter.height < min(msg.axFrame.height * 0.35, 12.0) {
                    // Leave off-screen bubbles unseen so they translate on demand if scrolled into view
                    continue
                }
            }
            if msg.direction == .incoming {
                candidates.append(msg)
            } else if msg.direction == .outgoing && includeOutgoing {
                candidates.append(msg)
            } else if msg.direction == .unknown {
                let retries = min((unknownDirectionRetries[msg.compositeKey] ?? 0) + 1, 4)
                unknownDirectionRetries[msg.compositeKey] = retries
                if retries == 3 {
                    Self.logger.warning("Skipped message with unknown direction after \(retries) checks in conv '\(conversationID.prefix(10), privacy: .public)' (ts=\(msg.timestampLabel ?? "none", privacy: .public), len=\(msg.text.count))")
                }
            }
        }

        // Prioritize newest visible messages first (bottom of viewport first)
        let prioritized: [WhatsAppMessage]
        if isFirstObservation && candidates.count > maxInitialBatch {
            prioritized = Array(candidates.suffix(maxInitialBatch))
        } else {
            prioritized = candidates
        }

        for msg in prioritized {
            seen.insert(msg.compositeKey)
        }
        seenFingerprintsByConversation[conversationID] = seen
        return prioritized.reversed()
    }

    private func pollOnce(trigger: String = "poll") {
        let snapshot = inspector.captureSnapshot()

        let waApp = AccessibilityHelper.findRunningWhatsApp()
        let waRunningApp = waApp.flatMap { NSRunningApplication(processIdentifier: $0.processIdentifier) }
        let isFrontmost = waApp.map { isWhatsAppFrontmostOrChatLingo($0.processIdentifier) } ?? false
        let isWhatsAppVisible = (waRunningApp != nil) && !(waRunningApp?.isHidden ?? true) && isFrontmost && snapshot.windowFrame.width > 0

        if snapshot.isRunning && snapshot.isAccessibilityTrusted {
            if let wa = waApp, wa.processIdentifier != observedPID {
                attachAXObserver(for: wa.processIdentifier)
            }
        } else {
            detachAXObserver()
        }

        let convID = snapshot.conversationID ?? snapshot.contactName
        let generation = handleConversationSwitchIfNeeded(convID)

        onSnapshotCached?(snapshot)
        let sig = Self.layoutSignature(for: snapshot, isVisible: isWhatsAppVisible)
        lastLayoutSignature = sig
        // 每秒校对实际窗口位置，修复系统移动浮窗或丢失通知后的漂移。
        onLayoutUpdated?(snapshot, isWhatsAppVisible, trigger)

        let degraded = snapshot.isRunning && snapshot.isAccessibilityTrusted && !snapshot.directionReliable
        onStateChanged?(StateUpdate(
            isWhatsAppRunning: snapshot.isRunning,
            isAccessibilityTrusted: snapshot.isAccessibilityTrusted,
            currentContact: snapshot.contactName,
            directionReliable: snapshot.directionReliable,
            autoTranslateDegraded: degraded,
            statusMessage: snapshot.diagnosticNote
        ))

        let settings = settingsProvider()
        guard settings.autoTranslateEnabled,
              snapshot.isRunning,
              snapshot.isAccessibilityTrusted,
              let activeConvID = convID, !activeConvID.isEmpty,
              !snapshot.messages.isEmpty else {
            return
        }

        let contact = snapshot.contactName ?? "当前聊天"
        updateLatestMessageIDs(conversationID: activeConvID, messages: snapshot.messages)
        translationService.coordinator.updateConversationContextBuffer(
            conversationID: activeConvID,
            messages: snapshot.messages
        )
        let newlyObserved = processBidirectionalSnapshotMessages(
            conversationID: activeConvID,
            contactName: contact,
            messages: snapshot.messages,
            directionReliable: snapshot.directionReliable,
            includeOutgoing: true,
            seedInitialAsSeen: false,
            viewportFrame: snapshot.messagesViewportFrame
        )

        for message in newlyObserved {
            Self.logger.info("Enqueued message translation conv=\(activeConvID.prefix(10), privacy: .public) gen=\(generation) messageID=\(message.fingerprint.prefix(10), privacy: .public) dir=\(message.direction.rawValue, privacy: .public)")
            let taskKey = message.compositeKey
            let task = Task { [weak self] in
                await self?.translateObservedMessage(
                    message,
                    conversationID: activeConvID,
                    chatContactName: contact,
                    expectedGeneration: generation
                )
                self?.removeInFlightTask(forKey: taskKey)
            }
            registerInFlightTask(task, forKey: taskKey)
        }
    }

    private func registerInFlightTask(_ task: Task<Void, Never>, forKey key: String) {
        generationLock.lock()
        _inFlightTasks[key] = task
        generationLock.unlock()
    }

    private func removeInFlightTask(forKey key: String) {
        generationLock.lock()
        _inFlightTasks.removeValue(forKey: key)
        generationLock.unlock()
    }

    /// Translates all currently visible messages in the active WhatsApp chat on demand
    /// (incoming EN↔ZH and outgoing original/reference display).
    public func translateVisibleMessagesNow(forceRetranslate: Bool = false) async {
        let snapshot = inspector.captureSnapshot()
        guard snapshot.isRunning, snapshot.isAccessibilityTrusted, !snapshot.messages.isEmpty,
              let convID = snapshot.conversationID ?? snapshot.contactName else { return }
        let contact = snapshot.contactName ?? "当前聊天"
        let gen = handleConversationSwitchIfNeeded(convID)
        updateLatestMessageIDs(conversationID: convID, messages: snapshot.messages)
        translationService.coordinator.updateConversationContextBuffer(conversationID: convID, messages: snapshot.messages)
        onLayoutUpdated?(snapshot, true, "manual_visible_translate")

        for msg in snapshot.messages {
            guard gen == currentGeneration() else { return }
            if msg.direction == .incoming || msg.direction == .outgoing {
                await translateObservedMessage(
                    msg,
                    conversationID: convID,
                    chatContactName: contact,
                    expectedGeneration: gen,
                    bypassCache: forceRetranslate
                )
            }
        }
    }

    /// Explicitly re-translates one message bypassing cache (triggered by the user's "重新翻译" button).
    /// If the new AI request fails, existing successful cache & displayed translation remain untouched.
    public func retranslateMessage(
        conversationID: String,
        messageID: String,
        sourceText: String,
        contactName: String,
        direction: MessageDirection
    ) async {
        let gen = currentGeneration()
        let snapshot = inspector.captureSnapshot()
        let matchedMsg = snapshot.messages.first(where: { $0.fingerprint == messageID }) ?? WhatsAppMessage(
            conversationID: conversationID,
            contactName: contactName,
            text: sourceText,
            direction: direction
        )
        await translateObservedMessage(
            matchedMsg,
            conversationID: conversationID,
            chatContactName: contactName,
            expectedGeneration: gen,
            bypassCache: true
        )
    }

    private func updateLatestMessageIDs(conversationID: String, messages: [WhatsAppMessage]) {
        let ids = Set(messages.map { $0.fingerprint })
        generationLock.withLock {
            latestMessageIDsByConversation[conversationID] = ids
        }
    }

    private func isMessageStillPresent(conversationID: String, messageID: String) -> Bool {
        generationLock.withLock {
            guard let ids = latestMessageIDsByConversation[conversationID] else {
                return true
            }
            return ids.contains(messageID)
        }
    }

    private func translateObservedMessage(
        _ message: WhatsAppMessage,
        conversationID: String,
        chatContactName: String,
        expectedGeneration: UInt64,
        bypassCache: Bool = false
    ) async {
        guard !Task.isCancelled, expectedGeneration == currentGeneration() else { return }

        let priorRecord = pipeline.record(conversationID: conversationID, messageID: message.fingerprint)
        if !bypassCache, let existing = priorRecord, existing.originalText == message.text {
            // Strict per-messageID deduplication: never duplicate an in-flight or already-completed message
            if existing.translationStatus == .translating || existing.translationStatus == .completed {
                return
            }
        }

        if !bypassCache || priorRecord == nil {
            pipeline.upsert(ManagedChatMessage(
                conversationID: conversationID,
                messageID: message.fingerprint,
                direction: message.direction,
                originalText: message.text,
                axFrame: message.axFrame,
                timestamp: message.timestampLabel,
                translationStatus: .translating
            ))
        }

        let settings = settingsProvider()

        // P5 Separation: OutgoingAutoSendTranslation matches show original Chinese marked "原文" without re-translating.
        if message.direction == .outgoing {
            if let record = draftRegistry.consumeMatch(conversationID: conversationID, sentText: message.text) {
                guard !Task.isCancelled, expectedGeneration == currentGeneration() else { return }
                pipeline.updateStatus(
                    conversationID: conversationID,
                    messageID: message.fingerprint,
                    status: .completed,
                    originalLanguage: record.targetLanguage,
                    translatedText: record.originalDraft,
                    translationLanguage: record.sourceLanguage,
                    sendTaskID: record.sendTaskID
                )
                let item = TranslationDisplayItem(
                    conversationID: conversationID,
                    messageID: message.fingerprint,
                    contactName: chatContactName,
                    sourceText: message.text,
                    translatedText: record.originalDraft,
                    sourceLanguage: record.targetLanguage,
                    targetLanguage: record.sourceLanguage,
                    providerName: "ChatLingo",
                    direction: .outgoing,
                    badgeLabel: "原文"
                )
                Self.logger.info("Matched auto-sent outgoing message to original draft task=\(record.sendTaskID.uuidString.prefix(8), privacy: .public) conv=\(conversationID.prefix(10), privacy: .public) messageID=\(message.fingerprint.prefix(10), privacy: .public)")
                onInlineTranslationProduced?(item, conversationID, expectedGeneration)
                return
            }
        }

        let detection = OfflineLanguageDetector.detectWithConfidence(message.text)
        guard !Task.isCancelled, expectedGeneration == currentGeneration() else { return }

        let policyDecision: MessageTranslationPolicy.Decision
        if message.direction == .outgoing {
            policyDecision = MessageTranslationPolicy.decideOutgoingAfterSend(
                text: message.text,
                settings: settings,
                detectedResult: detection
            )
        } else {
            policyDecision = MessageTranslationPolicy.decideIncoming(
                text: message.text,
                settings: settings,
                detectedResult: detection
            )
        }

        let effectiveSource: LanguageCode?
        let targetLanguage: LanguageCode
        let badgeOverride: String?
        switch policyDecision {
        case .skip(let reason):
            // V1.0: When local NaturalLanguage confidence is low on alphabetic incoming text and online AI is ready,
            // delegate language detection to the online provider instead of guessing locally.
            if reason == "low_confidence"
                && message.direction == .incoming
                && !settings.offlineMode
                && settings.translationSettings.onlineFirstEnabled
                && translationService.coordinator.router.isOnlineProviderReady(
                    settings.translationSettings.primaryProvider,
                    settings: settings.translationSettings
                ) {
                effectiveSource = nil
                targetLanguage = settings.incomingTargetLanguage
                badgeOverride = nil
            } else {
                pipeline.updateStatus(
                    conversationID: conversationID,
                    messageID: message.fingerprint,
                    status: .skipped,
                    originalLanguage: detection.language
                )
                Self.logger.info("Skipped message (conv=\(conversationID.prefix(10), privacy: .public), dir=\(message.direction.rawValue, privacy: .public), reason=\(reason, privacy: .public))")
                return
            }
        case .translate(_, let src, let dst, let badge):
            effectiveSource = src
            targetLanguage = dst
            badgeOverride = badge
        }

        let recentHistory = translationService.coordinator.recentMessages(for: conversationID)
        let context = TranslationContextBuilder.build(
            currentMessageID: message.fingerprint,
            currentDirection: message.direction,
            currentSenderName: message.senderName,
            recentConversationMessages: recentHistory,
            maxMessages: settings.translationSettings.clampedContextMessages,
            style: settings.translationSettings.translationStyle,
            customGlossary: settings.translationSettings.customGlossary
        )

        let request = TranslationRequest(
            messageID: message.fingerprint,
            conversationID: conversationID,
            sourceText: message.text,
            sourceLanguage: effectiveSource,
            targetLanguage: targetLanguage,
            direction: message.direction,
            context: context,
            translationMode: settings.offlineMode ? .offlineOnly : .onlineFirst,
            bypassCache: bypassCache
        )

        do {
            let result = try await translationService.translate(request: request)
            // Strict post-async re-validation: conversationID, messageID, existence, and non-duplication
            guard !Task.isCancelled,
                  expectedGeneration == currentGeneration(),
                  activeConversationIDSnapshot() == conversationID,
                  isMessageStillPresent(conversationID: conversationID, messageID: message.fingerprint) else {
                Self.logger.info("Discarded stale translation after conversation switch or removal (conv=\(conversationID.prefix(10), privacy: .public), gen=\(expectedGeneration))")
                if !Task.isCancelled, expectedGeneration == currentGeneration() {
                    scheduleRetry(message, conversationID: conversationID, delay: 1)
                }
                return
            }
            if !bypassCache,
               let existing = pipeline.record(conversationID: conversationID, messageID: message.fingerprint),
               existing.translationStatus == .completed,
               existing.originalText == message.text {
                return
            }

            if message.direction == .incoming && result.sourceLanguage != .zhCN {
                sqliteStore.setPreferredLanguage(result.sourceLanguage, forContact: chatContactName)
            }
            let displayContact: String
            if let sender = message.senderName, !sender.isEmpty {
                displayContact = "\(chatContactName) · \(sender)"
            } else {
                displayContact = chatContactName
            }
            let item = TranslationDisplayItem(
                conversationID: conversationID,
                messageID: message.fingerprint,
                translationID: result.translationID,
                contactName: displayContact,
                sourceText: result.sourceText,
                translatedText: result.translatedText,
                sourceLanguage: result.sourceLanguage,
                targetLanguage: result.targetLanguage,
                providerID: result.providerID,
                providerName: result.providerName,
                modelID: result.modelID,
                cacheHit: result.fromCache,
                apiRequestCount: result.apiRequestCount,
                direction: message.direction,
                badgeLabel: badgeOverride
            )
            pipeline.updateStatus(
                conversationID: conversationID,
                messageID: message.fingerprint,
                status: .completed,
                originalLanguage: result.sourceLanguage,
                translatedText: result.translatedText,
                translationLanguage: result.targetLanguage
            )
            workQueue.async { [weak self] in
                self?.translationFailureCounts.removeValue(forKey: message.compositeKey)
                self?.retryAfterByMessage.removeValue(forKey: message.compositeKey)
            }
            sqliteStore.saveHistoryItem(item, historyEnabled: settings.saveHistoryEnabled)
            Self.logger.info("Translated message (conv=\(conversationID.prefix(10), privacy: .public), gen=\(expectedGeneration), \(result.sourceLanguage.rawValue, privacy: .public)->\(result.targetLanguage.rawValue, privacy: .public), dir=\(message.direction.rawValue, privacy: .public), provider=\(result.providerID, privacy: .public), fallback=\(result.isFallback), cache=\(result.fromCache), latency=\(result.latencyMs)ms)")
            onInlineTranslationProduced?(item, conversationID, expectedGeneration)
            onTranslationProduced?(item)
        } catch {
            guard !Task.isCancelled, expectedGeneration == currentGeneration() else { return }
            // Never overwrite an existing successful translation when a manual re-translation fails
            if !(bypassCache && priorRecord?.translationStatus == .completed) {
                pipeline.updateStatus(conversationID: conversationID, messageID: message.fingerprint, status: .failed)
            }
            let reason = error.localizedDescription
            if !bypassCache {
                scheduleRetry(message, conversationID: conversationID, delay: nil)
            }
            Self.logger.error("Translation failed (conv=\(conversationID.prefix(10), privacy: .public), \(effectiveSource?.rawValue ?? "auto", privacy: .public)->\(targetLanguage.rawValue, privacy: .public)): \(reason, privacy: .public)")
            onError?("自动翻译失败：\(reason)")
        }
    }

    /// 清除已处理标记，让仍可见或再次出现的消息在延迟后重新翻译。
    private func scheduleRetry(_ message: WhatsAppMessage, conversationID: String, delay: TimeInterval?) {
        pipeline.updateStatus(conversationID: conversationID, messageID: message.fingerprint, status: .failed)
        workQueue.async { [weak self] in
            guard let self else { return }
            let key = message.compositeKey
            let count = (self.translationFailureCounts[key] ?? 0) + 1
            self.translationFailureCounts[key] = count
            let wait = delay ?? min(60.0 * pow(2.0, Double(min(count - 1, 4))), 900.0)
            self.retryAfterByMessage[key] = Date().addingTimeInterval(wait)
            self.seenFingerprintsByConversation[conversationID]?.remove(key)
        }
    }

    private func attachAXObserver(for pid: pid_t) {
        detachAXObserver()
        var observer: AXObserver?
        let callback: AXObserverCallback = { _, _, notification, refcon in
            guard let refcon = refcon else { return }
            let monitor = Unmanaged<IncomingMessageMonitor>.fromOpaque(refcon).takeUnretainedValue()
            monitor.scheduleThrottledRefresh(trigger: "ax_\(notification as String)")
        }
        guard AXObserverCreate(pid, callback, &observer) == .success, let obs = observer else {
            return
        }
        let appElement = AXUIElementCreateApplication(pid)
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        let notifications = [
            kAXMovedNotification,
            kAXResizedNotification,
            kAXWindowMiniaturizedNotification,
            kAXWindowDeminiaturizedNotification,
            kAXFocusedWindowChangedNotification,
            kAXMainWindowChangedNotification,
            kAXValueChangedNotification,
            kAXCreatedNotification,
            kAXTitleChangedNotification,
            kAXLayoutChangedNotification,
            kAXUIElementDestroyedNotification
        ]
        for notif in notifications {
            _ = AXObserverAddNotification(obs, appElement, notif as CFString, refcon)
        }
        DispatchQueue.main.async {
            CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .defaultMode)
        }
        axObserver = obs
        observedPID = pid
    }

    private func detachAXObserver() {
        if let obs = axObserver {
            DispatchQueue.main.async {
                CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .defaultMode)
            }
        }
        axObserver = nil
        observedPID = 0
    }
}
