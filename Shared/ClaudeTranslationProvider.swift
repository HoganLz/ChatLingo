import Foundation
import CoreFoundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(os)
import os
#endif

/// Independent Anthropic Claude translation provider using native `/v1/messages` REST protocol.
public final class ClaudeTranslationProvider: TranslationProvider, @unchecked Sendable {
    #if canImport(os)
    private static let logger = Logger(subsystem: "com.chatlingo.macos", category: "ClaudeProvider")
    #endif
    private static let anthropicVersion = "2023-06-01"

    public let providerID: String = ProviderIdentifier.claude.rawValue
    public var id: String { providerID }
    public let displayName: String = ProviderIdentifier.claude.displayName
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

    public func isConfigured() -> Bool {
        let cfg = configProvider()
        guard cfg.isEnabled else { return false }
        let key = (apiKeyProvider() ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return !key.isEmpty && resolveEndpointURL(baseURL: cfg.baseURL) != nil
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
        guard resolveEndpointURL(baseURL: cfg.baseURL) != nil else {
            return ProviderAvailability(isAvailable: false, summary: "API Base URL 无效")
        }
        return ProviderAvailability(isAvailable: true, summary: "就绪（模型：\(cfg.modelID)）")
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

        guard let endpointURL = resolveEndpointURL(baseURL: cfg.baseURL) else {
            throw TranslationError.providerUnavailable("\(displayName) Base URL 格式无效")
        }

        let modelID = (request.modelOverride?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
            ?? (cfg.modelID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? ProviderIdentifier.claude.defaultModelID : cfg.modelID)
        let timeout = request.timeoutSeconds ?? defaultTimeoutProvider()
        let prompt = TranslationPrompt.build(for: request)

        var urlRequest = URLRequest(url: endpointURL)
        urlRequest.httpMethod = "POST"
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        urlRequest.setValue(Self.anthropicVersion, forHTTPHeaderField: "anthropic-version")

        let payload: [String: Any] = [
            "model": modelID,
            "max_tokens": 2048,
            "temperature": 0.1,
            "system": prompt.systemPrompt,
            "messages": [
                ["role": "user", "content": prompt.userPrompt]
            ]
        ]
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
            throw ProviderHTTPHelper.mapHTTPError(providerName: displayName, statusCode: http.statusCode, bodyData: data)
        }

        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let contentBlocks = json["content"] as? [[String: Any]] else {
            throw TranslationError.invalidResponse("\(displayName) 响应缺少 content 字段")
        }

        if let stopReason = json["stop_reason"] as? String, stopReason == "max_tokens" {
            throw TranslationError.outputTruncated("\(displayName) stop_reason=max_tokens")
        }

        let joined = contentBlocks
            .filter { ($0["type"] as? String) == "text" }
            .compactMap { $0["text"] as? String }
            .joined()
        let translated = TranslationPrompt.cleanModelOutput(joined)
        guard !translated.isEmpty else {
            throw TranslationError.invalidResponse("\(displayName) 返回了空译文")
        }

        let resolvedSource = request.sourceLanguage ?? OfflineLanguageDetector.detect(trimmed) ?? .en
        #if canImport(os)
        Self.logger.notice("ProviderDiag provider=claude model=\(modelID, privacy: .public) src=\(resolvedSource.rawValue, privacy: .public) dst=\(request.targetLanguage.rawValue, privacy: .public) inLen=\(trimmed.count) outLen=\(translated.count) latencyMs=\(latencyMs)")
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
                providerID: .claude,
                modelID: res.modelID,
                success: true,
                latencyMs: res.latencyMs,
                message: "连接成功（模型 \(res.modelID)，耗时 \(res.latencyMs) ms）"
            )
        } catch {
            let elapsed = Int((CFAbsoluteTimeGetCurrent() - start) * 1000.0)
            return ProviderConnectionTestResult(
                providerID: .claude,
                modelID: cfg.modelID,
                success: false,
                latencyMs: elapsed,
                message: error.localizedDescription
            )
        }
    }

    public func resolveEndpointURL(baseURL: String) -> URL? {
        let trimmed = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let effective = trimmed.isEmpty ? ProviderIdentifier.claude.defaultBaseURL : trimmed
        guard let url = URL(string: effective), let scheme = url.scheme?.lowercased(), (scheme == "https" || scheme == "http") else {
            return nil
        }
        let cleaned = effective.hasSuffix("/") ? String(effective.dropLast()) : effective
        if cleaned.lowercased().hasSuffix("/messages") {
            return URL(string: cleaned)
        }
        if cleaned.lowercased().hasSuffix("/v1") {
            return URL(string: cleaned + "/messages")
        }
        return URL(string: cleaned + "/v1/messages")
    }
}
