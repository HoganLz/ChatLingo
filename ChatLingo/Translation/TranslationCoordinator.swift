import Foundation
import Network
import os
import ChatLingoShared

/// Unified translation orchestration layer combining:
/// - LanguageDetector (macOS NaturalLanguage + online delegation for low-confidence input)
/// - TranslationContextBuilder (per-conversation bounded recent context with privacy redaction)
/// - TranslationCache (in-memory TTL/LRU + in-flight request coalescing)
/// - TranslationRouter (Online AI First -> Backup -> Argos fallback + EWMA speed metrics)
/// - Network reachability monitor & live runtime status snapshot for UI
public final class TranslationCoordinator: @unchecked Sendable {
    private static let logger = Logger(subsystem: "com.chatlingo.macos", category: "TranslationCoordinator")

    public let router: TranslationRouter
    public let cache: TranslationCache
    public let openAIProvider: OpenAITranslationProvider
    public let geminiProvider: GeminiTranslationProvider
    public let claudeProvider: ClaudeTranslationProvider
    public let deepLProvider: DeepLTranslationProvider
    public let argosProvider: ArgosTranslateProvider

    private let settingsProvider: @Sendable () -> AppSettings
    private let stateLock = NSLock()
    private var recentMessagesByConversation: [String: [WhatsAppMessage]] = [:]
    private var lastRuntimeStatus: TranslationRuntimeStatus = TranslationRuntimeStatus()
    private var isNetworkReachable: Bool = true
    private var lastArgosAvailable: Bool = false

    private let pathMonitor: NWPathMonitor
    private let monitorQueue = DispatchQueue(label: "com.chatlingo.network.monitor", qos: .utility)

    public var onRuntimeStatusChanged: (@Sendable (TranslationRuntimeStatus) -> Void)?

    public init(
        settingsProvider: @escaping @Sendable () -> AppSettings,
        argosProvider: ArgosTranslateProvider? = nil,
        openAIProvider: OpenAITranslationProvider? = nil,
        geminiProvider: GeminiTranslationProvider? = nil,
        claudeProvider: ClaudeTranslationProvider? = nil,
        deepLProvider: DeepLTranslationProvider? = nil,
        apiKeyResolver: (@Sendable (ProviderIdentifier) -> String?)? = nil,
        urlSession: URLSession = .shared,
        cache: TranslationCache = TranslationCache(),
        metricsTracker: ProviderMetricsTracker = ProviderMetricsTracker()
    ) {
        self.settingsProvider = settingsProvider
        self.cache = cache

        let keyResolver: @Sendable (ProviderIdentifier) -> String? = apiKeyResolver ?? { id in
            guard id.isOnlineProvider else { return "local" }
            return KeychainStore.load(key: id.keychainAccountKey)
        }

        let argos = argosProvider ?? ArgosTranslateProvider()
        let openai = openAIProvider ?? OpenAITranslationProvider(
            configProvider: { settingsProvider().translationSettings.config(for: .openai) },
            offlineModeProvider: { settingsProvider().offlineMode },
            apiKeyProvider: { keyResolver(.openai) },
            defaultTimeoutProvider: { settingsProvider().translationSettings.clampedTimeoutSeconds },
            session: urlSession
        )
        let gemini = geminiProvider ?? GeminiTranslationProvider(
            configProvider: { settingsProvider().translationSettings.config(for: .gemini) },
            offlineModeProvider: { settingsProvider().offlineMode },
            apiKeyProvider: { keyResolver(.gemini) },
            defaultTimeoutProvider: { settingsProvider().translationSettings.clampedTimeoutSeconds },
            session: urlSession
        )
        let claude = claudeProvider ?? ClaudeTranslationProvider(
            configProvider: { settingsProvider().translationSettings.config(for: .claude) },
            offlineModeProvider: { settingsProvider().offlineMode },
            apiKeyProvider: { keyResolver(.claude) },
            defaultTimeoutProvider: { settingsProvider().translationSettings.clampedTimeoutSeconds },
            session: urlSession
        )
        let deepl = deepLProvider ?? DeepLTranslationProvider(
            configProvider: { settingsProvider().translationSettings.config(for: .deepl) },
            offlineModeProvider: { settingsProvider().offlineMode },
            apiKeyProvider: { keyResolver(.deepl) },
            defaultTimeoutProvider: { settingsProvider().translationSettings.clampedTimeoutSeconds },
            session: urlSession
        )

        self.argosProvider = argos
        self.openAIProvider = openai
        self.geminiProvider = gemini
        self.claudeProvider = claude
        self.deepLProvider = deepl

        self.router = TranslationRouter(
            providers: [
                .openai: openai,
                .gemini: gemini,
                .claude: claude,
                .deepl: deepl,
                .argos: argos
            ],
            settingsProvider: settingsProvider,
            apiKeyResolver: keyResolver,
            metricsTracker: metricsTracker
        )

        self.pathMonitor = NWPathMonitor()
        self.pathMonitor.pathUpdateHandler = { [weak self] path in
            guard let self = self else { return }
            let online = (path.status == .satisfied)
            self.stateLock.lock()
            self.isNetworkReachable = online
            self.stateLock.unlock()
            self.publishCurrentStatus()
        }
        self.pathMonitor.start(queue: monitorQueue)
    }

    deinit {
        pathMonitor.cancel()
    }

    /// Updates the in-memory bounded message buffer for a conversation so TranslationContextBuilder
    /// can attach 2-3 recent relevant messages without ever uploading full chat history.
    public func updateConversationContextBuffer(conversationID: String, messages: [WhatsAppMessage]) {
        guard !conversationID.isEmpty else { return }
        let tail = Array(messages.suffix(12))
        stateLock.lock()
        recentMessagesByConversation[conversationID] = tail
        // Cap number of tracked conversations in memory
        if recentMessagesByConversation.count > 40 {
            if let victim = recentMessagesByConversation.keys.first(where: { $0 != conversationID }) {
                recentMessagesByConversation.removeValue(forKey: victim)
            }
        }
        stateLock.unlock()
    }

    public func clearConversationContextBuffer(conversationID: String) {
        stateLock.lock()
        recentMessagesByConversation.removeValue(forKey: conversationID)
        stateLock.unlock()
    }

    public func clearAllContextBuffers() {
        stateLock.lock()
        recentMessagesByConversation.removeAll()
        stateLock.unlock()
    }

    public func recentMessages(for conversationID: String?) -> [WhatsAppMessage] {
        guard let cid = conversationID, !cid.isEmpty else { return [] }
        stateLock.lock()
        defer { stateLock.unlock() }
        return recentMessagesByConversation[cid] ?? []
    }

    /// Main V1.0 translation entry point.
    public func translate(request: TranslationRequest) async throws -> TranslationResult {
        let trimmed = request.sourceText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw TranslationError.emptyInput }

        let appSettings = settingsProvider()
        let tSettings = appSettings.translationSettings

        // 1. Resolve source language locally using NaturalLanguage; delegate low confidence to online provider if allowed
        let resolvedSource: LanguageCode?
        if let explicit = request.sourceLanguage {
            resolvedSource = explicit
        } else if appSettings.autoDetectLanguage {
            let analysis = LanguageDetector.analyze(trimmed)
            if let lang = analysis.language, !analysis.shouldDelegateToOnlineProvider {
                resolvedSource = lang
            } else if analysis.shouldDelegateToOnlineProvider && !appSettings.offlineMode && tSettings.onlineFirstEnabled {
                // Allow online provider to detect source language natively without local guessing
                resolvedSource = nil
            } else {
                resolvedSource = analysis.language ?? appSettings.manualSourceLanguage
            }
        } else {
            resolvedSource = appSettings.manualSourceLanguage
        }

        if let src = resolvedSource, src == request.targetLanguage {
            throw TranslationError.sameLanguage(src)
        }

        // 2. Build bounded privacy-safe context if caller did not supply one explicitly
        let effectiveContext: TranslationContext?
        if let provided = request.context {
            effectiveContext = provided
        } else if let cid = request.conversationID, !cid.isEmpty, tSettings.clampedContextMessages > 0 {
            let recent = recentMessages(for: cid)
            effectiveContext = TranslationContextBuilder.build(
                currentMessageID: request.messageID,
                currentDirection: request.direction,
                recentConversationMessages: recent,
                maxMessages: tSettings.clampedContextMessages,
                style: tSettings.translationStyle,
                customGlossary: tSettings.customGlossary
            )
        } else if !tSettings.customGlossary.isEmpty || tSettings.translationStyle != .natural {
            effectiveContext = TranslationContext(
                chatType: .unknown,
                direction: request.direction,
                recentMessages: [],
                style: tSettings.translationStyle,
                customGlossary: tSettings.customGlossary
            )
        } else {
            effectiveContext = nil
        }

        let effectiveMode: TranslationMode
        if appSettings.offlineMode {
            effectiveMode = .offlineOnly
        } else {
            effectiveMode = request.translationMode
        }

        let enrichedRequest = TranslationRequest(
            requestID: request.requestID,
            messageID: request.messageID,
            conversationID: request.conversationID,
            sourceText: trimmed,
            sourceLanguage: resolvedSource,
            targetLanguage: request.targetLanguage,
            direction: request.direction,
            context: effectiveContext,
            translationMode: effectiveMode,
            timeoutSeconds: request.timeoutSeconds ?? tSettings.clampedTimeoutSeconds,
            modelOverride: request.modelOverride,
            preferredProviderOverride: request.preferredProviderOverride,
            promptVersion: request.promptVersion,
            bypassCache: request.bypassCache
        )

        // 3. Cache & in-flight request deduplication + structured audit logging
        let startTime = CFAbsoluteTimeGetCurrent()
        let sourceTextHash = WhatsAppMessage.sha256Hex(trimmed)
        let (predictedProvider, predictedModel) = router.predictedPrimaryProvider(for: enrichedRequest, appSettings: appSettings)
        let configVersion = TranslationCache.makeConfigVersion(
            promptVersion: enrichedRequest.promptVersion,
            style: tSettings.translationStyle,
            customGlossary: tSettings.customGlossary
        )
        let useCache = tSettings.cacheEnabled && request.translationMode != .directSingleProvider

        let result: TranslationResult
        let cacheHit: Bool
        let calledExternalAPI: Bool

        if let msgID = enrichedRequest.messageID, !msgID.isEmpty {
            let convID = (enrichedRequest.conversationID?.isEmpty == false) ? enrichedRequest.conversationID! : "default"
            let msgKey = MessageTranslationCacheKey(
                conversationID: convID,
                messageID: msgID,
                sourceTextHash: sourceTextHash,
                targetLanguage: request.targetLanguage.rawValue,
                provider: predictedProvider.rawValue,
                modelID: predictedModel,
                translationConfigVersion: configVersion
            )
            let outcome = try await cache.getOrTranslateMessage(
                key: msgKey,
                sourceText: trimmed,
                targetLanguage: request.targetLanguage,
                cacheEnabled: useCache,
                bypassCache: enrichedRequest.bypassCache
            ) { [router] in
                try await router.route(request: enrichedRequest)
            }
            result = outcome.result
            cacheHit = outcome.cacheHit
            calledExternalAPI = outcome.calledExternalAPI
        } else {
            let cacheKey = TranslationCacheKey(
                sourceText: trimmed,
                sourceLanguage: resolvedSource,
                targetLanguage: request.targetLanguage,
                context: effectiveContext,
                providerID: predictedProvider.rawValue,
                modelID: predictedModel,
                promptVersion: enrichedRequest.promptVersion
            )
            let res = try await cache.getOrCoalesce(
                key: cacheKey,
                cacheEnabled: useCache,
                ttlSeconds: tSettings.cacheTTLSeconds,
                maxEntries: tSettings.cacheMaxEntries,
                bypassCache: enrichedRequest.bypassCache
            ) { [router] in
                try await router.route(request: enrichedRequest)
            }
            result = res
            cacheHit = res.fromCache
            calledExternalAPI = !res.fromCache && (res.providerID != ProviderIdentifier.argos.rawValue)
        }

        let elapsedMs = max(result.latencyMs, Int((CFAbsoluteTimeGetCurrent() - startTime) * 1000.0))
        let transHash = String(WhatsAppMessage.sha256Hex(result.translatedText).prefix(12))
        let cacheStatus = enrichedRequest.bypassCache ? "cacheBypass" : (cacheHit ? "cacheHit" : "cacheMiss")
        Self.logger.info("TranslationAudit messageID=\((enrichedRequest.messageID ?? "none").prefix(12), privacy: .public) translationID=\(result.translationID.uuidString.prefix(8), privacy: .public) sourceTextHash=\(sourceTextHash.prefix(12), privacy: .public) fullTranslationHash=\(transHash, privacy: .public) cache=\(cacheStatus, privacy: .public) provider=\(result.providerID, privacy: .public) modelID=\(result.modelID, privacy: .public) requestID=\(enrichedRequest.requestID.uuidString.prefix(8), privacy: .public) calledExternalAPI=\(calledExternalAPI) apiRequestCount=\(result.apiRequestCount) latencyMs=\(elapsedMs)")

        updateStatusAfterResult(result)
        return result
    }

    /// Runs an explicit connection & latency test for one provider (used by AI Settings UI).
    public func testProviderConnection(_ providerID: ProviderIdentifier) async -> ProviderConnectionTestResult {
        let appSettings = settingsProvider()
        if appSettings.offlineMode && providerID.isOnlineProvider {
            return ProviderConnectionTestResult(
                providerID: providerID,
                modelID: appSettings.translationSettings.config(for: providerID).modelID,
                success: false,
                latencyMs: 0,
                message: "已开启离线模式，禁止发起在线连接测试"
            )
        }

        let timeout = max(appSettings.translationSettings.clampedTimeoutSeconds, 5.0)
        switch providerID {
        case .openai:
            let res = await openAIProvider.testConnection(timeoutSeconds: timeout)
            recordTestMetric(res)
            return res
        case .gemini:
            let res = await geminiProvider.testConnection(timeoutSeconds: timeout)
            recordTestMetric(res)
            return res
        case .claude:
            let res = await claudeProvider.testConnection(timeoutSeconds: timeout)
            recordTestMetric(res)
            return res
        case .deepl:
            let res = await deepLProvider.testConnection(timeoutSeconds: timeout)
            recordTestMetric(res)
            return res
        case .argos:
            let start = CFAbsoluteTimeGetCurrent()
            let avail = await argosProvider.healthCheck()
            let ms = Int((CFAbsoluteTimeGetCurrent() - start) * 1000.0)
            setArgosAvailable(avail.isAvailable)
            let res = ProviderConnectionTestResult(
                providerID: .argos,
                modelID: ProviderIdentifier.argos.defaultModelID,
                success: avail.isAvailable,
                latencyMs: ms,
                message: avail.summary
            )
            recordTestMetric(res)
            return res
        }
    }

    public func refreshArgosStatus() async -> ProviderAvailability {
        let avail = await argosProvider.healthCheck()
        setArgosAvailable(avail.isAvailable)
        publishCurrentStatus()
        return avail
    }

    private func setArgosAvailable(_ available: Bool) {
        stateLock.withLock {
            lastArgosAvailable = available
        }
    }

    public func currentRuntimeStatus() -> TranslationRuntimeStatus {
        let appSettings = settingsProvider()
        let tSettings = appSettings.translationSettings
        let metrics = router.allHealthMetrics()

        stateLock.lock()
        let prev = lastRuntimeStatus
        let netOK = isNetworkReachable
        let argosOK = lastArgosAvailable
        stateLock.unlock()

        let modeDesc: String
        if appSettings.offlineMode {
            modeDesc = "纯离线模式（仅 Argos 本地）"
        } else if !tSettings.onlineFirstEnabled {
            modeDesc = "本地优先（Argos）"
        } else if tSettings.autoSelectFastestEnabled {
            modeDesc = tSettings.argosFallbackEnabled
                ? "在线 AI 自动择优 · Argos 兜底"
                : "在线 AI 自动择优（仅在线）"
        } else {
            modeDesc = tSettings.argosFallbackEnabled
                ? "在线 AI 优先 · Argos 离线兜底"
                : "仅在线 AI（已关闭 Argos 兜底）"
        }

        return TranslationRuntimeStatus(
            activeProviderID: prev.activeProviderID,
            activeProviderName: prev.activeProviderName,
            activeModelID: prev.activeModelID,
            runningModeDescription: modeDesc,
            lastLatencyMs: prev.lastLatencyMs,
            lastWasFallback: prev.lastWasFallback,
            lastFromCache: prev.lastFromCache,
            argosAvailable: argosOK,
            isNetworkAvailable: netOK,
            providerMetrics: metrics
        )
    }

    public func cleanupOnExit() {
        pathMonitor.cancel()
        clearAllContextBuffers()
        argosProvider.terminateActiveProcesses()
    }

    private func recordTestMetric(_ result: ProviderConnectionTestResult) {
        if result.success {
            router.metricsTracker.recordSuccess(provider: result.providerID, latencyMs: result.latencyMs)
        } else {
            router.metricsTracker.recordFailure(provider: result.providerID, errorSummary: result.message)
        }
        publishCurrentStatus()
    }

    private func updateStatusAfterResult(_ result: TranslationResult) {
        stateLock.lock()
        let netOK = isNetworkReachable
        let argosOK = (result.providerID == ProviderIdentifier.argos.rawValue) ? true : lastArgosAvailable
        lastArgosAvailable = argosOK
        lastRuntimeStatus = TranslationRuntimeStatus(
            activeProviderID: result.providerID,
            activeProviderName: result.providerName,
            activeModelID: result.modelID,
            runningModeDescription: lastRuntimeStatus.runningModeDescription,
            lastLatencyMs: result.latencyMs,
            lastWasFallback: result.isFallback,
            lastFromCache: result.fromCache,
            argosAvailable: argosOK,
            isNetworkAvailable: netOK,
            providerMetrics: router.allHealthMetrics()
        )
        stateLock.unlock()
        publishCurrentStatus()
    }

    private func publishCurrentStatus() {
        let snapshot = currentRuntimeStatus()
        onRuntimeStatusChanged?(snapshot)
    }
}
