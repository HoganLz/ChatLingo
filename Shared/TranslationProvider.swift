import Foundation

/// Unified replaceable translation provider protocol (V1.0 request-based interface + legacy convenience).
public protocol TranslationProvider: Sendable {
    var providerID: String { get }
    var id: String { get }
    var displayName: String { get }
    var isOfflineCapable: Bool { get }

    func translate(request: TranslationRequest) async throws -> TranslationResult

    func translate(
        text: String,
        sourceLanguage: LanguageCode,
        targetLanguage: LanguageCode
    ) async throws -> TranslationResult

    func detectLanguage(text: String) async -> LanguageCode?

    func supportedLanguages() async -> [LanguageCode]

    func checkAvailability() async -> ProviderAvailability
}

public extension TranslationProvider {
    var providerID: String { id }
    var id: String { providerID }

    func translate(request: TranslationRequest) async throws -> TranslationResult {
        let resolvedSource = request.sourceLanguage
            ?? OfflineLanguageDetector.detect(request.sourceText)
            ?? .en
        return try await translate(
            text: request.sourceText,
            sourceLanguage: resolvedSource,
            targetLanguage: request.targetLanguage
        )
    }

    func translate(
        text: String,
        sourceLanguage: LanguageCode,
        targetLanguage: LanguageCode
    ) async throws -> TranslationResult {
        let req = TranslationRequest(
            sourceText: text,
            sourceLanguage: sourceLanguage,
            targetLanguage: targetLanguage
        )
        return try await translate(request: req)
    }

    func detectLanguage(text: String) async -> LanguageCode? {
        OfflineLanguageDetector.detect(text)
    }

    func supportedLanguages() async -> [LanguageCode] {
        LanguageCode.allCases
    }
}
