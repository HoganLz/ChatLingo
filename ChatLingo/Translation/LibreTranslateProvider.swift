import Foundation
import ChatLingoShared

/// Configurable LibreTranslate HTTP provider (supports self-hosted local or remote LibreTranslate instances).
/// Never bundles paid API keys; optional user-provided API key is loaded from macOS Keychain.
public final class LibreTranslateProvider: TranslationProvider, @unchecked Sendable {
    public let id = "libretranslate"
    public let displayName = "LibreTranslate (可配置服务)"
    public let isOfflineCapable = false

    private let endpointProvider: @Sendable () -> String
    private let offlineModeProvider: @Sendable () -> Bool
    private let apiKeyProvider: @Sendable () -> String?
    private let session: URLSession

    public init(
        endpointProvider: @escaping @Sendable () -> String,
        offlineModeProvider: @escaping @Sendable () -> Bool,
        apiKeyProvider: @escaping @Sendable () -> String? = { KeychainStore.load(key: "libretranslate_api_key") },
        session: URLSession = .shared
    ) {
        self.endpointProvider = endpointProvider
        self.offlineModeProvider = offlineModeProvider
        self.apiKeyProvider = apiKeyProvider
        self.session = session
    }

    public func detectLanguage(text: String) async -> LanguageCode? {
        OfflineLanguageDetector.detect(text)
    }

    public func supportedLanguages() async -> [LanguageCode] {
        guard let baseURL = normalizedBaseURL() else { return [] }
        if offlineModeProvider() && !isLoopback(url: baseURL) {
            return []
        }
        let langURL = baseURL.appendingPathComponent("languages")
        do {
            var request = URLRequest(url: langURL)
            request.timeoutInterval = 5
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                return []
            }
            guard let items = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
                return []
            }
            var result: [LanguageCode] = []
            for item in items {
                if let code = item["code"] as? String, let lang = LanguageCode.from(code: code), !result.contains(lang) {
                    result.append(lang)
                }
            }
            return result
        } catch {
            return []
        }
    }

    public func checkAvailability() async -> ProviderAvailability {
        guard let baseURL = normalizedBaseURL() else {
            return ProviderAvailability(isAvailable: false, summary: "LibreTranslate 服务地址无效")
        }
        if offlineModeProvider() && !isLoopback(url: baseURL) {
            return ProviderAvailability(isAvailable: false, summary: "离线模式已开启，已阻止访问远程地址 \(baseURL.absoluteString)")
        }
        let langs = await supportedLanguages()
        if langs.isEmpty {
            return ProviderAvailability(isAvailable: false, summary: "无法连接 LibreTranslate: \(baseURL.absoluteString)")
        }
        let list = langs.map { $0.rawValue }.joined(separator: ", ")
        return ProviderAvailability(isAvailable: true, summary: "已连接 \(baseURL.absoluteString)，支持: \(list)")
    }

    public func translate(
        text: String,
        sourceLanguage: LanguageCode,
        targetLanguage: LanguageCode
    ) async throws -> TranslationResult {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw TranslationError.emptyInput }

        if sourceLanguage == targetLanguage {
            throw TranslationError.sameLanguage(sourceLanguage)
        }

        guard let baseURL = normalizedBaseURL() else {
            throw TranslationError.providerUnavailable("LibreTranslate 地址格式错误")
        }
        if offlineModeProvider() && !isLoopback(url: baseURL) {
            throw TranslationError.offlineModeBlocked("远程 LibreTranslate (\(baseURL.host ?? "")) 在离线模式下不可用")
        }

        let translateURL = baseURL.appendingPathComponent("translate")
        var request = URLRequest(url: translateURL)
        request.httpMethod = "POST"
        request.timeoutInterval = 12
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        var payload: [String: Any] = [
            "q": trimmed,
            "source": sourceLanguage.argosCode,
            "target": targetLanguage.argosCode,
            "format": "text"
        ]
        if let apiKey = apiKeyProvider(), !apiKey.isEmpty {
            payload["api_key"] = apiKey
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let start = CFAbsoluteTimeGetCurrent()
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw TranslationError.networkError("无法访问 \(translateURL.absoluteString)：\(error.localizedDescription)")
        }
        let latencyMs = Int((CFAbsoluteTimeGetCurrent() - start) * 1000.0)

        guard let http = response as? HTTPURLResponse else {
            throw TranslationError.invalidResponse("非 HTTP 响应")
        }
        guard (200...299).contains(http.statusCode) else {
            let body = String(data: data, encoding: .utf8) ?? "HTTP \(http.statusCode)"
            if body.lowercased().contains("not supported") {
                throw TranslationError.missingModel(source: sourceLanguage, target: targetLanguage, detail: body)
            }
            throw TranslationError.networkError("HTTP \(http.statusCode): \(body)")
        }

        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let translatedText = json["translatedText"] as? String else {
            throw TranslationError.invalidResponse("响应中缺少 translatedText 字段")
        }

        return TranslationResult(
            sourceText: trimmed,
            translatedText: translatedText,
            sourceLanguage: sourceLanguage,
            targetLanguage: targetLanguage,
            providerID: id,
            providerName: displayName,
            latencyMs: latencyMs
        )
    }

    private func normalizedBaseURL() -> URL? {
        let raw = endpointProvider().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return nil }
        return URL(string: raw)
    }

    private func isLoopback(url: URL) -> Bool {
        guard let host = url.host?.lowercased() else { return false }
        return host == "127.0.0.1" || host == "localhost" || host == "::1"
    }
}
