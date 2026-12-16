import Foundation
import ChatLingoShared

/// High-level translation service facade preserving backwards compatibility with V0.x callers
/// while delegating real-time translation to the V1.0 TranslationCoordinator & multi-provider TranslationRouter.
public final class TranslationService: @unchecked Sendable {
    public let coordinator: TranslationCoordinator
    public let argosProvider: ArgosTranslateProvider
    public let appleProvider: AppleTranslationProvider
    public let libreProvider: LibreTranslateProvider

    private let settingsProvider: @Sendable () -> AppSettings

    public init(
        settingsProvider: @escaping @Sendable () -> AppSettings,
        argosProvider: ArgosTranslateProvider? = nil,
        appleProvider: AppleTranslationProvider? = nil,
        libreProvider: LibreTranslateProvider? = nil,
        coordinator: TranslationCoordinator? = nil,
        persistentCacheStore: SQLiteStore? = nil
    ) {
        self.settingsProvider = settingsProvider
        let resolvedArgos = argosProvider ?? coordinator?.argosProvider ?? ArgosTranslateProvider()
        self.argosProvider = resolvedArgos
        self.appleProvider = appleProvider ?? AppleTranslationProvider()
        self.libreProvider = libreProvider ?? LibreTranslateProvider(
            endpointProvider: { settingsProvider().libreTranslateEndpoint },
            offlineModeProvider: { settingsProvider().offlineMode }
        )
        self.coordinator = coordinator ?? TranslationCoordinator(
            settingsProvider: settingsProvider,
            argosProvider: resolvedArgos,
            cache: TranslationCache(persistentStore: persistentCacheStore)
        )
    }

    public func provider(for engine: TranslationEngineType) -> TranslationProvider {
        switch engine {
        case .argos: return argosProvider
        case .apple: return appleProvider
        case .libreTranslate: return libreProvider
        }
    }

    /// Resolves the effective legacy engine on the current macOS version.
    /// On macOS 15, Apple TranslationSession(installedSource:target:) is unavailable, so automatically switches to Argos.
    public func effectiveEngine(preferred: TranslationEngineType) -> TranslationEngineType {
        if preferred == .apple && !AppleTranslationProvider.isRuntimeSupportedOnCurrentOS {
            return .argos
        }
        return preferred
    }

    public func activeProvider() -> TranslationProvider {
        provider(for: effectiveEngine(preferred: settingsProvider().selectedEngine))
    }

    public func detectLanguage(text: String) async -> LanguageCode? {
        OfflineLanguageDetector.detect(text)
    }

    /// V1.0 full-request entry point carrying messageID, conversationID, direction, and bounded context.
    public func translate(request: TranslationRequest) async throws -> TranslationResult {
        try await coordinator.translate(request: request)
    }

    /// Backwards-compatible translation entry point used by existing callers and tests.
    /// Automatically routes through TranslationCoordinator (Online AI First -> Backup -> Argos offline fallback),
    /// while honoring explicit legacy `engineOverride` when requested.
    public func translate(
        text: String,
        sourceLanguage: LanguageCode?,
        targetLanguage: LanguageCode,
        engineOverride: TranslationEngineType? = nil,
        conversationID: String? = nil,
        messageID: String? = nil,
        direction: MessageDirection = .incoming,
        context: TranslationContext? = nil
    ) async throws -> TranslationResult {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw TranslationError.emptyInput }

        let settings = settingsProvider()

        // Honor explicit legacy engine override (e.g. LibreTranslate or Apple)
        if let explicitEngine = engineOverride {
            let resolvedEngine = effectiveEngine(preferred: explicitEngine)
            let resolvedSource: LanguageCode
            if let explicit = sourceLanguage {
                resolvedSource = explicit
            } else if settings.autoDetectLanguage, let detected = OfflineLanguageDetector.detect(trimmed) {
                resolvedSource = detected
            } else {
                resolvedSource = settings.manualSourceLanguage
            }
            if resolvedSource == targetLanguage {
                throw TranslationError.sameLanguage(resolvedSource)
            }
            if resolvedEngine != .argos {
                return try await provider(for: resolvedEngine).translate(
                    text: trimmed,
                    sourceLanguage: resolvedSource,
                    targetLanguage: targetLanguage
                )
            }
            let req = TranslationRequest(
                messageID: messageID,
                conversationID: conversationID,
                sourceText: trimmed,
                sourceLanguage: resolvedSource,
                targetLanguage: targetLanguage,
                direction: direction,
                context: context,
                translationMode: .offlineOnly,
                preferredProviderOverride: .argos
            )
            return try await coordinator.translate(request: req)
        }

        // Legacy LibreTranslate explicitly selected without any configured online AI provider
        if settings.selectedEngine == .libreTranslate && !settings.offlineMode && !settings.translationSettings.onlineFirstEnabled {
            let resolvedSource = sourceLanguage ?? OfflineLanguageDetector.detect(trimmed) ?? settings.manualSourceLanguage
            if resolvedSource == targetLanguage {
                throw TranslationError.sameLanguage(resolvedSource)
            }
            do {
                return try await libreProvider.translate(
                    text: trimmed,
                    sourceLanguage: resolvedSource,
                    targetLanguage: targetLanguage
                )
            } catch {
                // Fall back to coordinator / Argos
            }
        }

        let request = TranslationRequest(
            messageID: messageID,
            conversationID: conversationID,
            sourceText: trimmed,
            sourceLanguage: sourceLanguage,
            targetLanguage: targetLanguage,
            direction: direction,
            context: context,
            translationMode: settings.offlineMode ? .offlineOnly : .onlineFirst
        )
        return try await coordinator.translate(request: request)
    }

    /// Checks availability of engines without unnecessarily connecting to localhost:5000
    /// unless LibreTranslate is actively selected by the user.
    public func checkAllAvailability() async -> [TranslationEngineType: ProviderAvailability] {
        let settings = settingsProvider()
        async let argos = coordinator.refreshArgosStatus()
        async let apple = appleProvider.checkAvailability()

        let libre: ProviderAvailability
        if settings.selectedEngine == .libreTranslate {
            libre = await libreProvider.checkAvailability()
        } else {
            libre = ProviderAvailability(
                isAvailable: false,
                summary: "备用引擎（未启用，切换为 LibreTranslate 后检测连接）"
            )
        }

        return [
            .argos: await argos,
            .apple: await apple,
            .libreTranslate: libre
        ]
    }

    /// Cleans up any running local translation subprocesses and caches on app termination.
    public func cleanupOnExit() {
        coordinator.cleanupOnExit()
    }
}
