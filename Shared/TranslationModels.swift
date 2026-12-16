import Foundation

/// Canonical identifiers for all translation providers managed by ChatLingo V1.0.
public enum ProviderIdentifier: String, CaseIterable, Codable, Identifiable, Hashable, Sendable {
    case openai = "openai"
    case gemini = "gemini"
    case claude = "claude"
    case deepl = "deepl"
    case argos = "argos"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .openai: return "OpenAI (及兼容 API)"
        case .gemini: return "Google Gemini"
        case .claude: return "Anthropic Claude"
        case .deepl: return "DeepL"
        case .argos: return "Argos Translate (本地离线)"
        }
    }

    public var isOnlineProvider: Bool {
        self != .argos
    }

    /// Keychain account key for this provider's API secret (never stored in plain config files).
    public var keychainAccountKey: String {
        "chatlingo.provider.apikey.\(rawValue)"
    }

    public var defaultBaseURL: String {
        switch self {
        case .openai: return "https://api.openai.com/v1"
        case .gemini: return "https://generativelanguage.googleapis.com/v1beta"
        case .claude: return "https://api.anthropic.com"
        case .deepl: return "https://api-free.deepl.com"
        case .argos: return ""
        }
    }

    public var defaultModelID: String {
        switch self {
        case .openai: return "gpt-4o-mini"
        case .gemini: return "gemini-2.0-flash"
        case .claude: return "claude-3-5-haiku-latest"
        case .deepl: return "deepl-default"
        case .argos: return "argos-local"
        }
    }

    public var defaultBackupModelID: String {
        switch self {
        case .openai: return "gpt-4.1-mini"
        case .gemini: return "gemini-2.0-flash-lite"
        case .claude: return "claude-3-5-sonnet-latest"
        case .deepl: return "deepl-default"
        case .argos: return "argos-local"
        }
    }

    /// Ordered online providers available for selection as primary/backup engines.
    public static var onlineProviders: [ProviderIdentifier] {
        [.openai, .gemini, .claude, .deepl]
    }
}

/// Execution mode for a single translation request.
public enum TranslationMode: String, Codable, Equatable, Hashable, Sendable {
    /// Online AI primary -> backup -> Argos offline fallback.
    case onlineFirst = "online_first"
    /// Strict local offline only (Argos); zero external network calls permitted.
    case offlineOnly = "offline_only"
    /// Explicitly test or invoke a single provider without automatic fallback.
    case directSingleProvider = "direct_single"
}

/// User-configurable tone/style guidance passed to AI translation prompts.
public enum TranslationStyle: String, CaseIterable, Codable, Identifiable, Hashable, Sendable {
    case natural = "natural"
    case business = "business"
    case technical = "technical"
    case casual = "casual"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .natural: return "智能自适应（推荐）"
        case .business: return "商务专业"
        case .technical: return "技术研发"
        case .casual: return "日常口语"
        }
    }

    public var promptGuidance: String {
        switch self {
        case .natural:
            return "Match the register of the original message automatically: natural business tone for business messages, accurate terminology for technical discussions, and natural conversational phrasing for casual chat."
        case .business:
            return "Prefer clear, polite, natural business communication while preserving every detail."
        case .technical:
            return "Prefer precise software engineering, API, and technical terminology while preserving all parameters and identifiers verbatim."
        case .casual:
            return "Prefer natural everyday conversational phrasing while preserving full meaning and nuance."
        }
    }
}

/// Chat type metadata carried inside translation context (never includes phone numbers or contact records).
public enum TranslationChatType: String, Codable, Equatable, Hashable, Sendable {
    case direct = "direct"
    case group = "group"
    case unknown = "unknown"
}

/// A single privacy-sanitized preceding message included in translation context.
public struct TranslationContextMessage: Equatable, Hashable, Codable, Sendable {
    /// Sanitized role label (e.g. "Me", "Other", "Participant A") — never phone numbers or PII.
    public let senderLabel: String
    public let direction: MessageDirection
    public let text: String

    public init(senderLabel: String, direction: MessageDirection, text: String) {
        self.senderLabel = senderLabel
        self.direction = direction
        self.text = text
    }
}

/// Bounded, privacy-safe conversational context for semantic AI translation.
public struct TranslationContext: Equatable, Hashable, Codable, Sendable {
    public let chatType: TranslationChatType
    public let currentSenderLabel: String?
    public let direction: MessageDirection
    public let recentMessages: [TranslationContextMessage]
    public let style: TranslationStyle
    public let customGlossary: [String: String]

    public init(
        chatType: TranslationChatType = .unknown,
        currentSenderLabel: String? = nil,
        direction: MessageDirection = .incoming,
        recentMessages: [TranslationContextMessage] = [],
        style: TranslationStyle = .natural,
        customGlossary: [String: String] = [:]
    ) {
        self.chatType = chatType
        self.currentSenderLabel = currentSenderLabel
        self.direction = direction
        self.recentMessages = recentMessages
        self.style = style
        self.customGlossary = customGlossary
    }


}

/// Unified request payload accepted by all ChatLingo V1.0 TranslationProvider implementations.
public struct TranslationRequest: Equatable, Sendable {
    public let requestID: UUID
    public let messageID: String?
    public let conversationID: String?
    public let sourceText: String
    /// Nil indicates low-confidence or unspecified source language (delegated to online provider when allowed).
    public let sourceLanguage: LanguageCode?
    public let targetLanguage: LanguageCode
    public let direction: MessageDirection
    public let context: TranslationContext?
    public let translationMode: TranslationMode
    public let timeoutSeconds: TimeInterval?
    public let modelOverride: String?
    public let preferredProviderOverride: ProviderIdentifier?
    public let promptVersion: String
    /// When true (e.g. user explicitly clicks "重新翻译"), bypasses cache read and forces a fresh translation.
    public let bypassCache: Bool

    public init(
        requestID: UUID = UUID(),
        messageID: String? = nil,
        conversationID: String? = nil,
        sourceText: String,
        sourceLanguage: LanguageCode?,
        targetLanguage: LanguageCode,
        direction: MessageDirection = .incoming,
        context: TranslationContext? = nil,
        translationMode: TranslationMode = .onlineFirst,
        timeoutSeconds: TimeInterval? = nil,
        modelOverride: String? = nil,
        preferredProviderOverride: ProviderIdentifier? = nil,
        promptVersion: String = TranslationPrompt.currentVersion,
        bypassCache: Bool = false
    ) {
        self.requestID = requestID
        self.messageID = messageID
        self.conversationID = conversationID
        self.sourceText = sourceText
        self.sourceLanguage = sourceLanguage
        self.targetLanguage = targetLanguage
        self.direction = direction
        self.context = context
        self.translationMode = translationMode
        self.timeoutSeconds = timeoutSeconds
        self.modelOverride = modelOverride
        self.preferredProviderOverride = preferredProviderOverride
        self.promptVersion = promptVersion
        self.bypassCache = bypassCache
    }
}

/// Per-provider non-secret configuration (API keys are NEVER stored here; they live exclusively in macOS Keychain).
public struct ProviderConfig: Codable, Equatable, Sendable {
    public var providerID: ProviderIdentifier
    public var isEnabled: Bool
    public var baseURL: String
    public var modelID: String
    public var backupModelID: String

    public init(
        providerID: ProviderIdentifier,
        isEnabled: Bool,
        baseURL: String? = nil,
        modelID: String? = nil,
        backupModelID: String? = nil
    ) {
        self.providerID = providerID
        self.isEnabled = isEnabled
        self.baseURL = baseURL ?? providerID.defaultBaseURL
        self.modelID = modelID ?? providerID.defaultModelID
        self.backupModelID = backupModelID ?? providerID.defaultBackupModelID
    }

    public static func defaultConfigs() -> [ProviderIdentifier: ProviderConfig] {
        [
            .openai: ProviderConfig(providerID: .openai, isEnabled: true),
            .gemini: ProviderConfig(providerID: .gemini, isEnabled: false),
            .claude: ProviderConfig(providerID: .claude, isEnabled: false),
            .deepl: ProviderConfig(providerID: .deepl, isEnabled: false),
            .argos: ProviderConfig(providerID: .argos, isEnabled: true)
        ]
    }
}

/// Health classification for a translation provider derived from recent telemetry.
public enum ProviderHealthStatus: String, Codable, Equatable, Sendable {
    case unknown = "未检测"
    case healthy = "健康"
    case degraded = "降级"
    case unhealthy = "不可用"
    case disabled = "已禁用"
    case unconfigured = "未配置密钥"
}

/// Real-time latency and failure telemetry tracked per provider by TranslationRouter.
public struct ProviderHealthMetrics: Equatable, Sendable {
    public let providerID: ProviderIdentifier
    public let status: ProviderHealthStatus
    public let lastLatencyMs: Int?
    public let averageLatencyMs: Int?
    public let ewmaLatencyMs: Double?
    public let p50LatencyMs: Int?
    public let p95LatencyMs: Int?
    public let totalRequests: Int
    public let recentFailureCount: Int
    public let consecutiveFailureCount: Int
    public let lastErrorSummary: String?
    public let lastUpdatedAt: Date?

    public init(
        providerID: ProviderIdentifier,
        status: ProviderHealthStatus = .unknown,
        lastLatencyMs: Int? = nil,
        averageLatencyMs: Int? = nil,
        ewmaLatencyMs: Double? = nil,
        p50LatencyMs: Int? = nil,
        p95LatencyMs: Int? = nil,
        totalRequests: Int = 0,
        recentFailureCount: Int = 0,
        consecutiveFailureCount: Int = 0,
        lastErrorSummary: String? = nil,
        lastUpdatedAt: Date? = nil
    ) {
        self.providerID = providerID
        self.status = status
        self.lastLatencyMs = lastLatencyMs
        self.averageLatencyMs = averageLatencyMs
        self.ewmaLatencyMs = ewmaLatencyMs
        self.p50LatencyMs = p50LatencyMs
        self.p95LatencyMs = p95LatencyMs
        self.totalRequests = totalRequests
        self.recentFailureCount = recentFailureCount
        self.consecutiveFailureCount = consecutiveFailureCount
        self.lastErrorSummary = lastErrorSummary
        self.lastUpdatedAt = lastUpdatedAt
    }
}

/// Result of an explicit connection & latency test triggered from AI Settings.
public struct ProviderConnectionTestResult: Equatable, Sendable {
    public let providerID: ProviderIdentifier
    public let modelID: String
    public let success: Bool
    public let httpStatus: Int?
    public let latencyMs: Int
    public let responsePreview: String?
    public let message: String
    public let testedAt: Date

    public init(
        providerID: ProviderIdentifier,
        modelID: String,
        success: Bool,
        httpStatus: Int? = nil,
        latencyMs: Int,
        responsePreview: String? = nil,
        message: String,
        testedAt: Date = Date()
    ) {
        self.providerID = providerID
        self.modelID = modelID
        self.success = success
        self.httpStatus = httpStatus
        self.latencyMs = latencyMs
        self.responsePreview = responsePreview
        self.message = message
        self.testedAt = testedAt
    }
}

/// Complete V1.0 multi-engine translation configuration (persisted in UserDefaults without secrets).
public struct TranslationSettings: Codable, Equatable, Sendable {
    public var onlineFirstEnabled: Bool = true
    public var argosFallbackEnabled: Bool = true
    public var primaryProvider: ProviderIdentifier = .openai
    public var backupProvider: ProviderIdentifier? = .gemini
    public var autoSwitchProviderEnabled: Bool = true
    public var autoSelectFastestEnabled: Bool = false
    /// Default 3.0s online timeout (user configurable within 1.0...30.0s).
    public var requestTimeoutSeconds: Double = 3.0
    /// Number of recent context messages attached per request (0...5, default 3).
    public var maxContextMessages: Int = 3
    public var translationStyle: TranslationStyle = .natural
    public var cacheEnabled: Bool = true
    public var cacheTTLSeconds: Double = 300.0
    public var cacheMaxEntries: Int = 500
    public var providerConfigs: [ProviderIdentifier: ProviderConfig] = ProviderConfig.defaultConfigs()
    /// Optional user-defined auxiliary glossary (NEVER core translation logic).
    public var customGlossary: [String: String] = [:]

    public init() {}

    public func config(for provider: ProviderIdentifier) -> ProviderConfig {
        providerConfigs[provider] ?? ProviderConfig(
            providerID: provider,
            isEnabled: provider == .openai || provider == .argos
        )
    }

    public mutating func updateConfig(_ config: ProviderConfig) {
        providerConfigs[config.providerID] = config
    }

    public var clampedTimeoutSeconds: Double {
        min(max(requestTimeoutSeconds, 1.0), 30.0)
    }

    public var clampedContextMessages: Int {
        min(max(maxContextMessages, 0), 5)
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        onlineFirstEnabled = try c.decodeIfPresent(Bool.self, forKey: .onlineFirstEnabled) ?? true
        argosFallbackEnabled = try c.decodeIfPresent(Bool.self, forKey: .argosFallbackEnabled) ?? true
        primaryProvider = try c.decodeIfPresent(ProviderIdentifier.self, forKey: .primaryProvider) ?? .openai
        backupProvider = try c.decodeIfPresent(ProviderIdentifier.self, forKey: .backupProvider)
        autoSwitchProviderEnabled = try c.decodeIfPresent(Bool.self, forKey: .autoSwitchProviderEnabled) ?? true
        autoSelectFastestEnabled = try c.decodeIfPresent(Bool.self, forKey: .autoSelectFastestEnabled) ?? false
        requestTimeoutSeconds = try c.decodeIfPresent(Double.self, forKey: .requestTimeoutSeconds) ?? 3.0
        maxContextMessages = try c.decodeIfPresent(Int.self, forKey: .maxContextMessages) ?? 3
        translationStyle = try c.decodeIfPresent(TranslationStyle.self, forKey: .translationStyle) ?? .natural
        cacheEnabled = try c.decodeIfPresent(Bool.self, forKey: .cacheEnabled) ?? true
        cacheTTLSeconds = try c.decodeIfPresent(Double.self, forKey: .cacheTTLSeconds) ?? 300.0
        cacheMaxEntries = try c.decodeIfPresent(Int.self, forKey: .cacheMaxEntries) ?? 500
        var merged = ProviderConfig.defaultConfigs()
        if let decodedConfigs = try c.decodeIfPresent([ProviderIdentifier: ProviderConfig].self, forKey: .providerConfigs) {
            for (k, v) in decodedConfigs {
                merged[k] = v
            }
        }
        providerConfigs = merged
        customGlossary = try c.decodeIfPresent([String: String].self, forKey: .customGlossary) ?? [:]
    }
}

/// Snapshot of live translation subsystem state shown in Menu Bar & AI Settings monitor.
public struct TranslationRuntimeStatus: Equatable, Sendable {
    public let activeProviderID: String
    public let activeProviderName: String
    public let activeModelID: String
    public let runningModeDescription: String
    public let lastLatencyMs: Int?
    public let lastWasFallback: Bool
    public let lastFromCache: Bool
    public let argosAvailable: Bool
    public let isNetworkAvailable: Bool
    public let providerMetrics: [ProviderIdentifier: ProviderHealthMetrics]

    public init(
        activeProviderID: String = ProviderIdentifier.argos.rawValue,
        activeProviderName: String = ProviderIdentifier.argos.displayName,
        activeModelID: String = ProviderIdentifier.argos.defaultModelID,
        runningModeDescription: String = "在线 AI 优先 · Argos 离线兜底",
        lastLatencyMs: Int? = nil,
        lastWasFallback: Bool = false,
        lastFromCache: Bool = false,
        argosAvailable: Bool = false,
        isNetworkAvailable: Bool = true,
        providerMetrics: [ProviderIdentifier: ProviderHealthMetrics] = [:]
    ) {
        self.activeProviderID = activeProviderID
        self.activeProviderName = activeProviderName
        self.activeModelID = activeModelID
        self.runningModeDescription = runningModeDescription
        self.lastLatencyMs = lastLatencyMs
        self.lastWasFallback = lastWasFallback
        self.lastFromCache = lastFromCache
        self.argosAvailable = argosAvailable
        self.isNetworkAvailable = isNetworkAvailable
        self.providerMetrics = providerMetrics
    }
}
