import Foundation
import CoreGraphics
import CryptoKit
import ChatLingoShared

/// Represents a single message observed from the WhatsApp UI.
public struct WhatsAppMessage: Identifiable, Equatable, Sendable {
    public let id: String
    public let conversationID: String
    public let contactName: String
    public let text: String
    public let originalTextHash: String
    public let direction: MessageDirection
    public let senderName: String?
    public let timestampLabel: String?
    public let occurrenceIndex: Int
    public let axFrame: CGRect
    public let observedAt: Date
    public let fingerprint: String

    public init(
        conversationID: String = "",
        contactName: String,
        text: String,
        direction: MessageDirection,
        senderName: String? = nil,
        timestampLabel: String? = nil,
        occurrenceIndex: Int = 0,
        axFrame: CGRect = .zero,
        observedAt: Date = Date()
    ) {
        let effectiveConvID = conversationID.isEmpty ? contactName : conversationID
        self.conversationID = effectiveConvID
        self.contactName = contactName
        self.text = text
        self.originalTextHash = Self.sha256Hex(text.trimmingCharacters(in: .whitespacesAndNewlines))
        self.direction = direction
        self.senderName = senderName
        self.timestampLabel = timestampLabel
        self.occurrenceIndex = occurrenceIndex
        self.axFrame = axFrame
        self.observedAt = observedAt
        self.fingerprint = Self.computeFingerprint(
            conversationID: effectiveConvID,
            contact: contactName,
            direction: direction,
            text: text,
            senderName: senderName,
            timestampLabel: timestampLabel,
            occurrenceIndex: occurrenceIndex
        )
        self.id = self.fingerprint
    }

    /// Composite unique key binding conversationID + messageID + originalTextHash.
    public var compositeKey: String {
        "\(conversationID)::\(fingerprint)::\(originalTextHash)"
    }

    public static func sha256Hex(_ input: String) -> String {
        let digest = SHA256.hash(data: Data(input.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    public static func computeFingerprint(
        conversationID: String = "",
        contact: String,
        direction: MessageDirection,
        text: String,
        senderName: String? = nil,
        timestampLabel: String? = nil,
        occurrenceIndex: Int = 0
    ) -> String {
        let cid = (conversationID.isEmpty ? contact : conversationID).trimmingCharacters(in: .whitespacesAndNewlines)
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let s = (senderName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let ts = (timestampLabel ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = "\(cid)|\(direction.rawValue)|\(s)|\(ts)|\(occurrenceIndex)|\(t)"
        return sha256Hex(normalized)
    }
}


/// Single authoritative translation record bound 1-to-1 to a WhatsApp message.
/// Preview (pure UI truncation), Hover (full display), Copy, and History ALL read exclusively from `fullTranslation`.
public struct TranslationRecord: Identifiable, Equatable, Sendable {
    public var id: String { "\(conversationID)::\(messageID)" }
    public let conversationID: String
    public let messageID: String
    public let sourceTextHash: String
    public let targetLanguage: LanguageCode
    public let translationID: UUID
    public let fullTranslation: String
    public let provider: String
    public let modelID: String
    public let status: MessageTranslationStatus
    public let cacheHit: Bool
    public let apiRequestCount: Int

    public var fullTranslationHash: String {
        WhatsAppMessage.sha256Hex(fullTranslation)
    }

    public init(
        conversationID: String,
        messageID: String,
        sourceTextHash: String,
        targetLanguage: LanguageCode,
        translationID: UUID = UUID(),
        fullTranslation: String,
        provider: String,
        modelID: String,
        status: MessageTranslationStatus = .completed,
        cacheHit: Bool = false,
        apiRequestCount: Int = 0
    ) {
        self.conversationID = conversationID
        self.messageID = messageID
        self.sourceTextHash = sourceTextHash
        self.targetLanguage = targetLanguage
        self.translationID = translationID
        self.fullTranslation = fullTranslation
        self.provider = provider
        self.modelID = modelID
        self.status = status
        self.cacheHit = cacheHit
        self.apiRequestCount = apiRequestCount
    }
}

/// Record displayed in the floating overlay or optional local history.
public struct TranslationDisplayItem: Identifiable, Equatable, Sendable {
    public let id: UUID
    /// Stable conversation identifier for strict cross-chat isolation.
    public let conversationID: String?
    /// Unique WhatsApp message fingerprint binding 1-to-1 between original bubble and inline translation.
    public let messageID: String?
    /// Authoritative translationID shared identically by preview, hover, copy, and cache.
    public let translationID: UUID
    public let contactName: String
    public let sourceText: String
    public let translatedText: String
    public let sourceLanguage: LanguageCode
    public let targetLanguage: LanguageCode
    public let providerID: String
    public let providerName: String
    public let modelID: String
    public let cacheHit: Bool
    public let apiRequestCount: Int
    public let direction: MessageDirection
    /// Optional explicit badge override (e.g. "原文" for Chinese->English auto-sent messages, "参考译文" for outgoing English).
    public let badgeLabel: String?
    public let createdAt: Date

    public init(
        id: UUID = UUID(),
        conversationID: String? = nil,
        messageID: String? = nil,
        translationID: UUID = UUID(),
        contactName: String,
        sourceText: String,
        translatedText: String,
        sourceLanguage: LanguageCode,
        targetLanguage: LanguageCode,
        providerID: String = "",
        providerName: String,
        modelID: String = "",
        cacheHit: Bool = false,
        apiRequestCount: Int = 0,
        direction: MessageDirection,
        badgeLabel: String? = nil,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.conversationID = conversationID
        self.messageID = messageID
        self.translationID = translationID
        self.contactName = contactName
        self.sourceText = sourceText
        self.translatedText = translatedText
        self.sourceLanguage = sourceLanguage
        self.targetLanguage = targetLanguage
        self.providerID = providerID.isEmpty ? providerName : providerID
        self.providerName = providerName
        self.modelID = modelID.isEmpty ? (providerID.isEmpty ? providerName : providerID) : modelID
        self.cacheHit = cacheHit
        self.apiRequestCount = apiRequestCount
        self.direction = direction
        self.badgeLabel = badgeLabel
        self.createdAt = createdAt
    }
}

/// Lifecycle status for a unified managed message in MessageTranslationPipeline.
public enum MessageTranslationStatus: String, Codable, Equatable, Sendable {
    case pending
    case translating
    case completed
    case skipped
    case failed
}

/// Unified message state tracked by MessageTranslationPipeline for BOTH incoming and outgoing messages.
public struct ManagedChatMessage: Identifiable, Equatable, Sendable {
    public var id: String { "\(conversationID)::\(messageID)" }
    public let conversationID: String
    public let messageID: String
    public let direction: MessageDirection
    public let originalText: String
    public var originalLanguage: LanguageCode?
    public var translatedText: String?
    public var translationLanguage: LanguageCode?
    public var axFrame: CGRect
    public let timestamp: String?
    public var translationStatus: MessageTranslationStatus
    public var sendTaskID: UUID?

    public init(
        conversationID: String,
        messageID: String,
        direction: MessageDirection,
        originalText: String,
        originalLanguage: LanguageCode? = nil,
        translatedText: String? = nil,
        translationLanguage: LanguageCode? = nil,
        axFrame: CGRect = .zero,
        timestamp: String? = nil,
        translationStatus: MessageTranslationStatus = .pending,
        sendTaskID: UUID? = nil
    ) {
        self.conversationID = conversationID
        self.messageID = messageID
        self.direction = direction
        self.originalText = originalText
        self.originalLanguage = originalLanguage
        self.translatedText = translatedText
        self.translationLanguage = translationLanguage
        self.axFrame = axFrame
        self.timestamp = timestamp
        self.translationStatus = translationStatus
        self.sendTaskID = sendTaskID
    }
}

/// Selected translation backend type.
public enum TranslationEngineType: String, CaseIterable, Codable, Identifiable, Sendable {
    case argos = "argos"
    case apple = "apple"
    case libreTranslate = "libretranslate"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .argos: return "Argos Translate (本地离线)"
        case .apple: return "Apple Translation (系统)"
        case .libreTranslate: return "LibreTranslate (可配置服务)"
        }
    }
}

/// User-configurable application settings (persisted in UserDefaults; secrets stored in Keychain).
public struct AppSettings: Codable, Equatable, Sendable {
    public var autoTranslateEnabled: Bool = true
    public var autoTranslateOutgoingEnabled: Bool = true
    public var autoDetectLanguage: Bool = true
    public var manualSourceLanguage: LanguageCode = .en
    public var incomingTargetLanguage: LanguageCode = .zhCN
    public var defaultOutgoingTargetLanguage: LanguageCode = .en
    public var selectedEngine: TranslationEngineType = .argos
    /// Offline mode kill switch: when true, ALL external network translation requests are immediately blocked.
    public var offlineMode: Bool = false
    /// Privacy default: history saving is OFF unless explicitly enabled by user.
    public var saveHistoryEnabled: Bool = false
    public var libreTranslateEndpoint: String = "http://127.0.0.1:5000"
    public var overlayOpacity: Double = 0.94
    public var overlayPinned: Bool = true
    public var hotkeyDisplay: String = "⌥⌘T"
    public var hasCompletedOnboarding: Bool = false
    public var updateManifestURL: String = ""
    /// V1.0 multi-provider AI translation & routing configuration.
    public var translationSettings: TranslationSettings = TranslationSettings()

    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        autoTranslateEnabled = try c.decodeIfPresent(Bool.self, forKey: .autoTranslateEnabled) ?? true
        autoTranslateOutgoingEnabled = try c.decodeIfPresent(Bool.self, forKey: .autoTranslateOutgoingEnabled) ?? true
        autoDetectLanguage = try c.decodeIfPresent(Bool.self, forKey: .autoDetectLanguage) ?? true
        manualSourceLanguage = try c.decodeIfPresent(LanguageCode.self, forKey: .manualSourceLanguage) ?? .en
        incomingTargetLanguage = try c.decodeIfPresent(LanguageCode.self, forKey: .incomingTargetLanguage) ?? .zhCN
        defaultOutgoingTargetLanguage = try c.decodeIfPresent(LanguageCode.self, forKey: .defaultOutgoingTargetLanguage) ?? .en
        selectedEngine = try c.decodeIfPresent(TranslationEngineType.self, forKey: .selectedEngine) ?? .argos
        offlineMode = try c.decodeIfPresent(Bool.self, forKey: .offlineMode) ?? false
        saveHistoryEnabled = try c.decodeIfPresent(Bool.self, forKey: .saveHistoryEnabled) ?? false
        libreTranslateEndpoint = try c.decodeIfPresent(String.self, forKey: .libreTranslateEndpoint) ?? "http://127.0.0.1:5000"
        overlayOpacity = try c.decodeIfPresent(Double.self, forKey: .overlayOpacity) ?? 0.94
        overlayPinned = try c.decodeIfPresent(Bool.self, forKey: .overlayPinned) ?? true
        hotkeyDisplay = try c.decodeIfPresent(String.self, forKey: .hotkeyDisplay) ?? "⌥⌘T"
        hasCompletedOnboarding = try c.decodeIfPresent(Bool.self, forKey: .hasCompletedOnboarding) ?? false
        updateManifestURL = try c.decodeIfPresent(String.self, forKey: .updateManifestURL) ?? ""
        translationSettings = try c.decodeIfPresent(TranslationSettings.self, forKey: .translationSettings) ?? TranslationSettings()
    }
}
