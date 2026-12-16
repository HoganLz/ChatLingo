import Foundation
import CoreFoundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(os)
import os
#endif

/// Independent Google Gemini translation provider using native `generateContent` REST protocol.
/// Sends API key via `x-goog-api-key` header so credentials never appear in URLs or logs.
public final class GeminiTranslationProvider: TranslationProvider, @unchecked Sendable {
    #if canImport(os)
    private static let logger = Logger(subsystem: "com.chatlingo.macos", category: "GeminiProvider")
    #endif

    public let providerID: String = ProviderIdentifier.gemini.rawValue
    public var id: String { providerID }
    public let displayName: String = ProviderIdentifier.gemini.displayName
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
        return !key.isEmpty && resolveEndpointURL(baseURL: cfg.baseURL, modelID: cfg.modelID) != nil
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
        guard resolveEndpointURL(baseURL: cfg.baseURL, modelID: cfg.modelID) != nil else {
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

        let rawModel = (request.modelOverride?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
            ?? cfg.modelID
        let modelID = Self.sanitizeModelID(rawModel)

        guard let endpointURL = resolveEndpointURL(baseURL: cfg.baseURL, modelID: modelID) else {
            throw TranslationError.providerUnavailable("\(displayName) Base URL 或模型 ID 格式无效")
        }

        let timeout = request.timeoutSeconds ?? defaultTimeoutProvider()
        let prompt = TranslationPrompt.build(for: request)

        var urlRequest = URLRequest(url: endpointURL)
        urlRequest.httpMethod = "POST"
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")

        let payload: [String: Any] = [
            "system_instruction": [
                "parts": [
                    ["text": prompt.systemPrompt]
                ]
            ],
            "contents": [
                [
                    "role": "user",
                    "parts": [
                        ["text": prompt.userPrompt]
                    ]
                ]
            ],
            "generationConfig": [
                "temperature": 0.1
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
              let candidates = json["candidates"] as? [[String: Any]],
              let first = candidates.first else {
            throw TranslationError.invalidResponse("\(displayName) 响应缺少 candidates 字段")
        }

        if let finishReason = first["finishReason"] as? String, finishReason == "MAX_TOKENS" {
            throw TranslationError.outputTruncated("\(displayName) finishReason=MAX_TOKENS")
        }

        guard let content = first["content"] as? [String: Any],
              let parts = content["parts"] as? [[String: Any]] else {
            throw TranslationError.invalidResponse("\(displayName) 响应缺少 content.parts 字段")
        }

        let joined = parts.compactMap { $0["text"] as? String }.joined()
        let translated = TranslationPrompt.cleanModelOutput(joined)
        guard !translated.isEmpty else {
            throw TranslationError.invalidResponse("\(displayName) 返回了空译文")
        }

        let resolvedSource = request.sourceLanguage ?? OfflineLanguageDetector.detect(trimmed) ?? .en
        #if canImport(os)
        Self.logger.notice("ProviderDiag provider=gemini model=\(modelID, privacy: .public) src=\(resolvedSource.rawValue, privacy: .public) dst=\(request.targetLanguage.rawValue, privacy: .public) inLen=\(trimmed.count) outLen=\(translated.count) latencyMs=\(latencyMs)")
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

    public func testConnection(timeoutSeconds: TimeInterval = 10.0) async -> ProviderConnectionTestResult {
        let cfg = configProvider()
        let cleanModel = Self.sanitizeModelID(cfg.modelID)
        let start = CFAbsoluteTimeGetCurrent()
        let probeRequest = TranslationRequest(
            sourceText: "Good morning.",
            sourceLanguage: .en,
            targetLanguage: .zhCN,
            direction: .incoming,
            translationMode: .directSingleProvider,
            timeoutSeconds: max(timeoutSeconds, 8.0),
            modelOverride: cleanModel
        )
        do {
            let res = try await translate(request: probeRequest)
            return ProviderConnectionTestResult(
                providerID: .gemini,
                modelID: res.modelID,
                success: true,
                httpStatus: 200,
                latencyMs: res.latencyMs,
                responsePreview: res.translatedText,
                message: "Provider：\(displayName) | Model：\(res.modelID) | HTTP：200 | Latency：\(res.latencyMs) ms | Response：\(res.translatedText)"
            )
        } catch {
            let elapsed = Int((CFAbsoluteTimeGetCurrent() - start) * 1000.0)
            return ProviderConnectionTestResult(
                providerID: .gemini,
                modelID: cleanModel,
                success: false,
                httpStatus: nil,
                latencyMs: elapsed,
                responsePreview: nil,
                message: "Provider：\(displayName) | Model：\(cleanModel) | \(error.localizedDescription)"
            )
        }
    }

    /// Sanitizes a Gemini model ID: keeps only the first non-empty line, strips accidental whitespace/control chars,
    /// removes any repeated leading `models/` prefixes, and strips trailing `:generateContent`.
    public static func sanitizeModelID(_ raw: String) -> String {
        let firstLine = raw
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first(where: { !$0.isEmpty }) ?? ""
        var clean = firstLine
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.controlCharacters))
        while clean.hasPrefix("/") {
            clean.removeFirst()
        }
        while clean.lowercased().hasPrefix("models/") {
            clean = String(clean.dropFirst("models/".count))
        }
        if let colonRange = clean.range(of: ":generateContent", options: .caseInsensitive) {
            clean = String(clean[..<colonRange.lowerBound])
        }
        clean = clean.trimmingCharacters(in: .whitespacesAndNewlines)
        return clean.isEmpty ? ProviderIdentifier.gemini.defaultModelID : clean
    }

    public func resolveEndpointURL(baseURL: String, modelID: String) -> URL? {
        let trimmedBase = baseURL
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first(where: { !$0.isEmpty }) ?? ""
        let effective = trimmedBase.isEmpty ? ProviderIdentifier.gemini.defaultBaseURL : trimmedBase
        guard let url = URL(string: effective),
              let scheme = url.scheme?.lowercased(),
              (scheme == "https" || scheme == "http") else {
            return nil
        }

        var cleanedBase = effective
        while cleanedBase.hasSuffix("/") {
            cleanedBase.removeLast()
        }
        if cleanedBase.lowercased().hasSuffix("/models") {
            cleanedBase = String(cleanedBase.dropLast("/models".count))
        }

        let cleanModel = Self.sanitizeModelID(modelID)
        let allowed = CharacterSet.urlPathAllowed.subtracting(CharacterSet(charactersIn: "/:?#[]@"))
        guard let encodedModel = cleanModel.addingPercentEncoding(withAllowedCharacters: allowed),
              !encodedModel.isEmpty else {
            return nil
        }
        return URL(string: "\(cleanedBase)/models/\(encodedModel):generateContent")
    }
}
