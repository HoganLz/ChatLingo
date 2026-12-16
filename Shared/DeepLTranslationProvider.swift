import Foundation
import CoreFoundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(os)
import os
#endif

/// Independent DeepL REST API translation provider (`/v2/translate`).
/// Supports DeepL's native `context` field and cleanly reports unsupported languages (e.g. si/ta) for router fallback.
public final class DeepLTranslationProvider: TranslationProvider, @unchecked Sendable {
    #if canImport(os)
    private static let logger = Logger(subsystem: "com.chatlingo.macos", category: "DeepLProvider")
    #endif
    public static let supportedLanguageSet: Set<LanguageCode> = [.zhCN, .en, .ja, .ko]

    public let providerID: String = ProviderIdentifier.deepl.rawValue
    public var id: String { providerID }
    public let displayName: String = ProviderIdentifier.deepl.displayName
    public let isOfflineCapable: Bool = false

    private let configProvider: @Sendable () -> ProviderConfig
    private let offlineModeProvider: @Sendable () -> Bool
    private let apiKeyProvider: @Sendable () -> String?
    private let defaultTimeoutProvider: @Sendable () -> TimeInterval
    private let session: URLSession

    public init(
        configProvider: @escaping @Sendable () -> ProviderConfig,
        offlineModeProvider: @escaping @Sendable () -> Bool,
        apiKeyProvider: @escaping @Sendable () -> String?,
        defaultTimeoutProvider: @escaping @Sendable () -> TimeInterval = { 3.0 },
        session: URLSession = .shared
    ) {
        self.configProvider = configProvider
        self.offlineModeProvider = offlineModeProvider
        self.apiKeyProvider = apiKeyProvider
        self.defaultTimeoutProvider = defaultTimeoutProvider
        self.session = session
    }

    public func supportedLanguages() async -> [LanguageCode] {
        LanguageCode.allCases.filter { Self.supportedLanguageSet.contains($0) }
    }

    public func isConfigured() -> Bool {
        let cfg = configProvider()
        guard cfg.isEnabled else { return false }
        let key = (apiKeyProvider() ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return !key.isEmpty && resolveEndpointURL(baseURL: cfg.baseURL, apiKey: key) != nil
    }

    public func checkAvailability() async -> ProviderAvailability {
        let cfg = configProvider()
        if !cfg.isEnabled {
            return ProviderAvailability(isAvailable: false, summary: "已禁用")
        }
        if offlineModeProvider() {
            return ProviderAvailability(isAvailable: false, summary: "离线模式已开启，已禁止在线请求")
        }
        let key = (apiKeyProvider() ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if key.isEmpty {
            return ProviderAvailability(isAvailable: false, summary: "未配置 API Key（钥匙串）")
        }
        guard resolveEndpointURL(baseURL: cfg.baseURL, apiKey: key) != nil else {
            return ProviderAvailability(isAvailable: false, summary: "API Base URL 无效")
        }
        return ProviderAvailability(isAvailable: true, summary: "就绪（DeepL REST API）")
    }

    public func translate(request: TranslationRequest) async throws -> TranslationResult {
        let trimmed = request.sourceText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw TranslationError.emptyInput }

        if let src = request.sourceLanguage, src == request.targetLanguage {
            throw TranslationError.sameLanguage(src)
        }

        if offlineModeProvider() || request.translationMode == .offlineOnly {
            throw TranslationError.offlineModeBlocked("\(displayName) 在离线模式下被禁止调用")
        }

        let cfg = configProvider()
        guard cfg.isEnabled else {
            throw TranslationError.providerDisabled(displayName)
        }

        let apiKey = (apiKeyProvider() ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !apiKey.isEmpty else {
            throw TranslationError.missingAPIKey(displayName)
        }

        guard let targetCode = deeplTargetCode(for: request.targetLanguage) else {
            throw TranslationError.unsupportedLanguage(request.targetLanguage)
        }
        if let src = request.sourceLanguage, deeplSourceCode(for: src) == nil {
            throw TranslationError.unsupportedLanguage(src)
        }

        guard let endpointURL = resolveEndpointURL(baseURL: cfg.baseURL, apiKey: apiKey) else {
            throw TranslationError.providerUnavailable("\(displayName) Base URL 格式无效")
        }

        let timeout = request.timeoutSeconds ?? defaultTimeoutProvider()
        let modelID = cfg.modelID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? ProviderIdentifier.deepl.defaultModelID
            : cfg.modelID

        var urlRequest = URLRequest(url: endpointURL)
        urlRequest.httpMethod = "POST"
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.setValue("DeepL-Auth-Key \(apiKey)", forHTTPHeaderField: "Authorization")

        var payload: [String: Any] = [
            "text": [trimmed],
            "target_lang": targetCode
        ]
        if let src = request.sourceLanguage, let srcCode = deeplSourceCode(for: src) {
            payload["source_lang"] = srcCode
        }
        if let ctx = request.context, !ctx.recentMessages.isEmpty {
            let ctxString = ctx.recentMessages
                .map { "[\($0.senderLabel)]: \($0.text)" }
                .joined(separator: "\n")
            if !ctxString.isEmpty {
                payload["context"] = ctxString
            }
        }
        urlRequest.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let data: Data
        let http: HTTPURLResponse
        let latencyMs: Int
        do {
            (data, http, latencyMs) = try await ProviderHTTPHelper.performRequest(
                urlRequest,
                session: session,
                timeoutSeconds: timeout
            )
        } catch {
            throw ProviderHTTPHelper.mapTransportError(error, providerName: displayName, timeoutSeconds: timeout)
        }

        guard (200...299).contains(http.statusCode) else {
            if http.statusCode == 456 {
                throw TranslationError.rateLimited("\(displayName) 字符配额已用尽 (HTTP 456)")
            }
            throw ProviderHTTPHelper.mapHTTPError(providerName: displayName, statusCode: http.statusCode, bodyData: data)
        }

        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let translations = json["translations"] as? [[String: Any]],
              let first = translations.first,
              let translated = (first["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !translated.isEmpty else {
            throw TranslationError.invalidResponse("\(displayName) 响应缺少 translations[0].text")
        }

        let detectedCode = (first["detected_source_language"] as? String).flatMap { LanguageCode.from(code: $0) }
        let resolvedSource = request.sourceLanguage ?? detectedCode ?? OfflineLanguageDetector.detect(trimmed) ?? .en
        #if canImport(os)
        Self.logger.notice("ProviderDiag provider=deepl model=\(modelID, privacy: .public) src=\(resolvedSource.rawValue, privacy: .public) dst=\(request.targetLanguage.rawValue, privacy: .public) inLen=\(trimmed.count) outLen=\(translated.count) latencyMs=\(latencyMs)")
        #endif

        return TranslationResult(
            sourceText: trimmed,
            translatedText: translated,
            sourceLanguage: resolvedSource,
            targetLanguage: request.targetLanguage,
            providerID: providerID,
            providerName: displayName,
            modelID: modelID,
            latencyMs: latencyMs,
            duration: Double(latencyMs) / 1000.0,
            isFallback: false
        )
    }

    public func testConnection(timeoutSeconds: TimeInterval = 5.0) async -> ProviderConnectionTestResult {
        let cfg = configProvider()
        let start = CFAbsoluteTimeGetCurrent()
        let probeRequest = TranslationRequest(
            sourceText: "Good morning.",
            sourceLanguage: .en,
            targetLanguage: .zhCN,
            direction: .incoming,
            translationMode: .directSingleProvider,
            timeoutSeconds: timeoutSeconds
        )
        do {
            let res = try await translate(request: probeRequest)
            return ProviderConnectionTestResult(
                providerID: .deepl,
                modelID: res.modelID,
                success: true,
                latencyMs: res.latencyMs,
                message: "连接成功（DeepL，耗时 \(res.latencyMs) ms）"
            )
        } catch {
            let elapsed = Int((CFAbsoluteTimeGetCurrent() - start) * 1000.0)
            return ProviderConnectionTestResult(
                providerID: .deepl,
                modelID: cfg.modelID,
                success: false,
                latencyMs: elapsed,
                message: error.localizedDescription
            )
        }
    }

    public func resolveEndpointURL(baseURL: String, apiKey: String) -> URL? {
        let trimmed = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let defaultBase = apiKey.hasSuffix(":fx") ? "https://api-free.deepl.com" : "https://api.deepl.com"
        let effective = trimmed.isEmpty ? defaultBase : trimmed
        guard let url = URL(string: effective), let scheme = url.scheme?.lowercased(), (scheme == "https" || scheme == "http") else {
            return nil
        }
        let cleaned = effective.hasSuffix("/") ? String(effective.dropLast()) : effective
        if cleaned.lowercased().hasSuffix("/translate") {
            return URL(string: cleaned)
        }
        if cleaned.lowercased().hasSuffix("/v2") {
            return URL(string: cleaned + "/translate")
        }
        return URL(string: cleaned + "/v2/translate")
    }

    private func deeplSourceCode(for lang: LanguageCode) -> String? {
        switch lang {
        case .zhCN: return "ZH"
        case .en: return "EN"
        case .ja: return "JA"
        case .ko: return "KO"
        case .si, .ta: return nil
        }
    }

    private func deeplTargetCode(for lang: LanguageCode) -> String? {
        switch lang {
        case .zhCN: return "ZH-HANS"
        case .en: return "EN-US"
        case .ja: return "JA"
        case .ko: return "KO"
        case .si, .ta: return nil
        }
    }
}
