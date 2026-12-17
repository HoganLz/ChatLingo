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
    let offlineMode: Bool?
    let argosFallbackEnabled: Bool?
    let timeoutSeconds: Double?
    let translationStyle: TranslationStyle?
    let contextMessageCount: Int?
    let direction: MessageDirection?
    let contextMessages: [TranslationContextMessage]?
    let backupProvider: ProviderIdentifier?
    let backupBaseURL: String?
    let backupModel: String?
    let backupApiKey: String?
    let customGlossary: [String: String]?
}

/// 输出翻译结果或可展示的错误信息。
private struct CommandResponse: Encodable {
    let text: String?
    let error: String?
    let provider: String?
    let latencyMs: Int?
}

@main
struct SharedCommand {
    static func main() async {
        let response: CommandResponse
        do {
            let input = FileHandle.standardInput.readDataToEndOfFile()
            let command = try JSONDecoder().decode(CommandRequest.self, from: input)
            let offline = command.offlineMode ?? false
            let request = TranslationRequest(
                sourceText: command.text,
                sourceLanguage: command.sourceLanguage,
                targetLanguage: command.targetLanguage,
                context: TranslationContext(
                    direction: command.direction ?? .incoming,
                    recentMessages: Array((command.contextMessages ?? []).suffix(max(0, command.contextMessageCount ?? 0))),
                    style: command.translationStyle ?? .natural,
                    customGlossary: command.customGlossary ?? [:]
                ),
                translationMode: offline ? .offlineOnly : .directSingleProvider,
                timeoutSeconds: command.timeoutSeconds
            )
            let candidates: [ProviderIdentifier] = offline
                ? [.argos]
                : (command.provider == .argos ? [.argos] : [command.provider] +
                    (command.backupProvider.map { $0 == command.provider ? [] : [$0] } ?? []) +
                    ((command.argosFallbackEnabled ?? false) ? [.argos] : []))
            var lastError: Error?
            var translatedText: String?
            var selectedProvider: ProviderIdentifier?
            var latencyMs: Int?
            for candidate in candidates {
                let startedAt = DispatchTime.now().uptimeNanoseconds
                do {
                    let result = try await makeProvider(candidate, command: command, offlineMode: offline).translate(request: request)
                    if case .incomplete(let reason) = TranslationCompletenessValidator.validateTranslation(originalText: command.text, result: result) {
                        throw TranslationError.incompleteTranslation(reason)
                    }
                    translatedText = result.translatedText
                    selectedProvider = candidate
                    latencyMs = Int((DispatchTime.now().uptimeNanoseconds - startedAt) / 1_000_000)
                    break
                } catch {
                    lastError = error
                }
            }
            guard let translatedText else { throw lastError ?? TranslationError.providerUnavailable("没有可用的翻译引擎") }
            response = CommandResponse(text: translatedText, error: nil, provider: selectedProvider?.rawValue, latencyMs: latencyMs)
        } catch {
            response = CommandResponse(text: nil, error: error.localizedDescription, provider: nil, latencyMs: nil)
        }
        if let data = try? JSONEncoder().encode(response) {
            FileHandle.standardOutput.write(data)
        }
    }

    private static func makeProvider(_ providerID: ProviderIdentifier, command: CommandRequest, offlineMode: Bool) throws -> any TranslationProvider {
        let isBackup = providerID == command.backupProvider
        let config = ProviderConfig(providerID: providerID, isEnabled: true,
            baseURL: isBackup ? (command.backupBaseURL?.isEmpty == false ? command.backupBaseURL : nil) : command.baseURL,
            modelID: isBackup ? (command.backupModel?.isEmpty == false ? command.backupModel : nil) : command.model)
        let apiKey = isBackup ? (command.backupApiKey ?? "") : command.apiKey
        switch providerID {
        case .openai:
            return OpenAITranslationProvider(configProvider: { config }, offlineModeProvider: { offlineMode }, apiKeyProvider: { apiKey })
        case .gemini:
            return GeminiTranslationProvider(configProvider: { config }, offlineModeProvider: { offlineMode }, apiKeyProvider: { apiKey })
        case .claude:
            return ClaudeTranslationProvider(configProvider: { config }, offlineModeProvider: { offlineMode }, apiKeyProvider: { apiKey })
        case .deepl:
            return DeepLTranslationProvider(configProvider: { config }, offlineModeProvider: { offlineMode }, apiKeyProvider: { apiKey })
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
            return ArgosTranslateProvider(runtimeResolver: { runtime })
        }
    }
}
