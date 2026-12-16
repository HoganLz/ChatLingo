import Foundation
import ChatLingoShared

/// macOS 客户端默认从钥匙串读取在线翻译服务密钥。
public extension OpenAITranslationProvider {
    convenience init(configProvider: @escaping @Sendable () -> ProviderConfig, offlineModeProvider: @escaping @Sendable () -> Bool, defaultTimeoutProvider: @escaping @Sendable () -> TimeInterval = { 3.0 }, session: URLSession = .shared) {
        self.init(configProvider: configProvider, offlineModeProvider: offlineModeProvider, apiKeyProvider: { KeychainStore.load(key: ProviderIdentifier.openai.keychainAccountKey) }, defaultTimeoutProvider: defaultTimeoutProvider, session: session)
    }
}

public extension GeminiTranslationProvider {
    convenience init(configProvider: @escaping @Sendable () -> ProviderConfig, offlineModeProvider: @escaping @Sendable () -> Bool, defaultTimeoutProvider: @escaping @Sendable () -> TimeInterval = { 3.0 }, session: URLSession = .shared) {
        self.init(configProvider: configProvider, offlineModeProvider: offlineModeProvider, apiKeyProvider: { KeychainStore.load(key: ProviderIdentifier.gemini.keychainAccountKey) }, defaultTimeoutProvider: defaultTimeoutProvider, session: session)
    }
}

public extension ClaudeTranslationProvider {
    convenience init(configProvider: @escaping @Sendable () -> ProviderConfig, offlineModeProvider: @escaping @Sendable () -> Bool, defaultTimeoutProvider: @escaping @Sendable () -> TimeInterval = { 3.0 }, session: URLSession = .shared) {
        self.init(configProvider: configProvider, offlineModeProvider: offlineModeProvider, apiKeyProvider: { KeychainStore.load(key: ProviderIdentifier.claude.keychainAccountKey) }, defaultTimeoutProvider: defaultTimeoutProvider, session: session)
    }
}

public extension DeepLTranslationProvider {
    convenience init(configProvider: @escaping @Sendable () -> ProviderConfig, offlineModeProvider: @escaping @Sendable () -> Bool, defaultTimeoutProvider: @escaping @Sendable () -> TimeInterval = { 3.0 }, session: URLSession = .shared) {
        self.init(configProvider: configProvider, offlineModeProvider: offlineModeProvider, apiKeyProvider: { KeychainStore.load(key: ProviderIdentifier.deepl.keychainAccountKey) }, defaultTimeoutProvider: defaultTimeoutProvider, session: session)
    }
}
