import Foundation
import ChatLingoShared

/// 通过标准输入读取单次翻译，密钥和正文不写入命令行参数或日志。
private struct CommandRequest: Decodable {
    let provider: ProviderIdentifier
    let baseURL: String
    let model: String
    let apiKey: String
    let text: String
    let sourceLanguage: LanguageCode?
    let targetLanguage: LanguageCode
    let pythonPath: String?
    let bridgePath: String?
}

/// 输出翻译结果或可展示的错误信息。
private struct CommandResponse: Encodable {
    let text: String?
    let error: String?
}

@main
struct SharedCommand {
    static func main() async {
        let response: CommandResponse
        do {
            let input = FileHandle.standardInput.readDataToEndOfFile()
            let command = try JSONDecoder().decode(CommandRequest.self, from: input)
            let config = ProviderConfig(providerID: command.provider, isEnabled: true, baseURL: command.baseURL, modelID: command.model)
            let provider: any TranslationProvider
            switch command.provider {
            case .openai:
                provider = OpenAITranslationProvider(configProvider: { config }, offlineModeProvider: { false }, apiKeyProvider: { command.apiKey })
            case .gemini:
                provider = GeminiTranslationProvider(configProvider: { config }, offlineModeProvider: { false }, apiKeyProvider: { command.apiKey })
            case .claude:
                provider = ClaudeTranslationProvider(configProvider: { config }, offlineModeProvider: { false }, apiKeyProvider: { command.apiKey })
            case .deepl:
                provider = DeepLTranslationProvider(configProvider: { config }, offlineModeProvider: { false }, apiKeyProvider: { command.apiKey })
            case .argos:
                guard let python = command.pythonPath, let bridge = command.bridgePath,
                      FileManager.default.fileExists(atPath: python),
                      FileManager.default.fileExists(atPath: bridge) else {
                    throw TranslationError.providerUnavailable("请配置已安装 Argos Translate 的 Python 和桥接脚本")
                }
                var environment = ProcessInfo.processInfo.environment
                environment["PYTHONUTF8"] = "1"
                environment["PYTHONDONTWRITEBYTECODE"] = "1"
                let directory = URL(fileURLWithPath: bridge).deletingLastPathComponent()
                let runtime = RuntimeEnvironment(pythonExecutable: python, bridgeScriptPath: bridge,
                    isBundledRuntime: false, modelsDirectory: directory, cacheDirectory: directory,
                    processEnvironment: environment)
                provider = ArgosTranslateProvider(runtimeResolver: { runtime })
            }
            let request = TranslationRequest(sourceText: command.text, sourceLanguage: command.sourceLanguage, targetLanguage: command.targetLanguage)
            let result = try await provider.translate(request: request)
            if case .incomplete(let reason) = TranslationCompletenessValidator.validateTranslation(originalText: command.text, result: result) {
                throw TranslationError.incompleteTranslation(reason)
            }
            response = CommandResponse(text: result.translatedText, error: nil)
        } catch {
            response = CommandResponse(text: nil, error: error.localizedDescription)
        }
        if let data = try? JSONEncoder().encode(response) {
            FileHandle.standardOutput.write(data)
        }
    }
}
