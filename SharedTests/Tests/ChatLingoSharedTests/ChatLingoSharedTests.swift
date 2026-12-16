import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import ChatLingoShared

/// 覆盖共享规则、在线请求和离线拦截，不连接真实翻译服务。
@main
struct ChatLingoSharedTests {
    static func main() async throws {
        precondition(LanguageCode.from(code: " ZH_cn ") == .zhCN)
        precondition(LanguageCode.from(code: "en-GB") == .en)
        precondition(LanguageCode.from(code: "unknown") == nil)
        let request = TranslationRequest(sourceText: "hello", sourceLanguage: .en, targetLanguage: .zhCN)
        let prompt = TranslationPrompt.build(for: request)
        precondition(prompt.userPrompt.contains("<SOURCE_MESSAGE>\nhello\n</SOURCE_MESSAGE>"))
        precondition(prompt.systemPrompt.contains("Simplified Chinese"))
        precondition(TranslationPrompt.cleanModelOutput("<SOURCE_MESSAGE>你好</SOURCE_MESSAGE>") == "你好")
        let missingAmount = TranslationResult(sourceText: "Pay 120", translatedText: "付款", sourceLanguage: .en, targetLanguage: .zhCN, providerID: "test", providerName: "test", latencyMs: 1)
        guard case .incomplete = TranslationCompletenessValidator.validateTranslation(originalText: "Pay 120", result: missingAmount) else {
            fatalError("应识别遗漏的金额")
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        let config = ProviderConfig(providerID: .openai, isEnabled: true, baseURL: "https://example.test/v1", modelID: "test-model")
        let session = URLSession(configuration: configuration)
        let provider = OpenAITranslationProvider(configProvider: { config }, offlineModeProvider: { false }, apiKeyProvider: { "test-key" }, session: session)
        let result = try await provider.translate(request: request)
        precondition(result.translatedText == "你好")
        let offline = OpenAITranslationProvider(configProvider: { config }, offlineModeProvider: { true }, apiKeyProvider: { "test-key" }, session: session)
        do {
            _ = try await offline.translate(request: request)
            fatalError("离线模式不应发起在线请求")
        } catch TranslationError.offlineModeBlocked { }
        print("共享翻译模块检查通过")
    }
}

/// 返回固定内容并校验 API 地址、密钥和模型，避免连接真实服务。
private final class StubURLProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        var body = request.httpBody ?? Data()
        if body.isEmpty, let stream = request.httpBodyStream {
            stream.open()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count <= 0 { break }
                body.append(buffer, count: count)
            }
            stream.close()
        }
        guard request.url?.absoluteString == "https://example.test/v1/chat/completions",
              request.value(forHTTPHeaderField: "Authorization") == "Bearer test-key",
              let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              json["model"] as? String == "test-model" else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(#"{"choices":[{"message":{"content":"你好"}}]}"#.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() { }
}
