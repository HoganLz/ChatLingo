import Foundation

/// Direction of a WhatsApp chat message.
public enum MessageDirection: String, Codable, Sendable {
    case incoming
    case outgoing
    case unknown
}

/// Result of translating a single message or draft.
public struct TranslationResult: Equatable, Sendable {
    public let sourceText: String
    public let translatedText: String
    public let sourceLanguage: LanguageCode
    public let targetLanguage: LanguageCode
    public let providerID: String
    public let providerName: String
    public let modelID: String
    public let translationID: UUID
    public let apiRequestCount: Int
    public let latencyMs: Int
    public let duration: TimeInterval
    public let isFallback: Bool
    public let fromCache: Bool
    public let errorInformation: String?
    public let sentenceCount: Int
    public let translatedSentenceCount: Int
    public let allSegmentsSucceeded: Bool

    public init(
        sourceText: String,
        translatedText: String,
        sourceLanguage: LanguageCode,
        targetLanguage: LanguageCode,
        providerID: String,
        providerName: String,
        modelID: String = "",
        translationID: UUID = UUID(),
        apiRequestCount: Int = 0,
        latencyMs: Int,
        duration: TimeInterval? = nil,
        isFallback: Bool = false,
        fromCache: Bool = false,
        errorInformation: String? = nil,
        sentenceCount: Int = 1,
        translatedSentenceCount: Int = 1,
        allSegmentsSucceeded: Bool = true
    ) {
        self.sourceText = sourceText
        self.translatedText = translatedText
        self.sourceLanguage = sourceLanguage
        self.targetLanguage = targetLanguage
        self.providerID = providerID
        self.providerName = providerName
        self.modelID = modelID.isEmpty ? providerID : modelID
        self.translationID = translationID
        self.apiRequestCount = apiRequestCount
        self.latencyMs = latencyMs
        self.duration = duration ?? (Double(latencyMs) / 1000.0)
        self.isFallback = isFallback
        self.fromCache = fromCache
        self.errorInformation = errorInformation
        self.sentenceCount = sentenceCount
        self.translatedSentenceCount = translatedSentenceCount
        self.allSegmentsSucceeded = allSegmentsSucceeded
    }

    public func markedFromCache(translationID: UUID? = nil, apiRequestCount: Int? = nil) -> TranslationResult {
        TranslationResult(
            sourceText: sourceText,
            translatedText: translatedText,
            sourceLanguage: sourceLanguage,
            targetLanguage: targetLanguage,
            providerID: providerID,
            providerName: providerName,
            modelID: modelID,
            translationID: translationID ?? self.translationID,
            apiRequestCount: apiRequestCount ?? self.apiRequestCount,
            latencyMs: 0,
            duration: 0,
            isFallback: isFallback,
            fromCache: true,
            errorInformation: errorInformation,
            sentenceCount: sentenceCount,
            translatedSentenceCount: translatedSentenceCount,
            allSegmentsSucceeded: allSegmentsSucceeded
        )
    }

    public func withTrackingMetadata(translationID: UUID, apiRequestCount: Int, fromCache: Bool? = nil) -> TranslationResult {
        TranslationResult(
            sourceText: sourceText,
            translatedText: translatedText,
            sourceLanguage: sourceLanguage,
            targetLanguage: targetLanguage,
            providerID: providerID,
            providerName: providerName,
            modelID: modelID,
            translationID: translationID,
            apiRequestCount: apiRequestCount,
            latencyMs: latencyMs,
            duration: duration,
            isFallback: isFallback,
            fromCache: fromCache ?? self.fromCache,
            errorInformation: errorInformation,
            sentenceCount: sentenceCount,
            translatedSentenceCount: translatedSentenceCount,
            allSegmentsSucceeded: allSegmentsSucceeded
        )
    }

    public func markedAsFallback(errorInformation: String?) -> TranslationResult {
        TranslationResult(
            sourceText: sourceText,
            translatedText: translatedText,
            sourceLanguage: sourceLanguage,
            targetLanguage: targetLanguage,
            providerID: providerID,
            providerName: providerName,
            modelID: modelID,
            translationID: translationID,
            apiRequestCount: apiRequestCount,
            latencyMs: latencyMs,
            duration: duration,
            isFallback: true,
            fromCache: fromCache,
            errorInformation: errorInformation ?? self.errorInformation,
            sentenceCount: sentenceCount,
            translatedSentenceCount: translatedSentenceCount,
            allSegmentsSucceeded: allSegmentsSucceeded
        )
    }
}
