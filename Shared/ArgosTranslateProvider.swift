import Foundation
import CoreFoundation
#if canImport(os)
import os
#endif

/// Offline local translation provider backed by bundled/relocatable Python Argos Translate runtime.
/// Never relies on hardcoded developer paths or user environment variables.
public final class ArgosTranslateProvider: TranslationProvider, @unchecked Sendable {
    #if canImport(os)
    private static let logger = Logger(subsystem: "com.chatlingo.macos", category: "TranslationDiag")
    #endif
    public let providerID = ProviderIdentifier.argos.rawValue
    public let id = ProviderIdentifier.argos.rawValue
    public let displayName = "Argos Translate (本地离线)"
    public let isOfflineCapable = true

    private let runtimeResolver: @Sendable () -> RuntimeEnvironment?
    private let processLock = NSLock()
    private var activeProcesses: [Int32: Process] = [:]

    public init(runtimeResolver: @escaping @Sendable () -> RuntimeEnvironment?) {
        self.runtimeResolver = runtimeResolver
    }

    deinit {
        terminateActiveProcesses()
    }

    /// Explicit health check for the local Argos subprocess runtime.
    public func healthCheck() async -> ProviderAvailability {
        await checkAvailability()
    }

    /// Terminates any in-flight Argos subprocesses cleanly on app exit.
    public func terminateActiveProcesses() {
        processLock.lock()
        let procs = Array(activeProcesses.values)
        activeProcesses.removeAll()
        processLock.unlock()

        for proc in procs where proc.isRunning {
            proc.terminate()
        }
    }

    public func detectLanguage(text: String) async -> LanguageCode? {
        OfflineLanguageDetector.detect(text)
    }

    public func supportedLanguages() async -> [LanguageCode] {
        let availability = await checkAvailability()
        guard availability.isAvailable else { return [] }
        var langs = Set<LanguageCode>()
        for (src, dst) in availability.installedPairs {
            langs.insert(src)
            langs.insert(dst)
        }
        return LanguageCode.allCases.filter { langs.contains($0) }
    }

    public func checkAvailability() async -> ProviderAvailability {
        guard let runtime = runtimeResolver() else {
            return ProviderAvailability(
                isAvailable: false,
                summary: "未检测到内置离线翻译运行时（请在“引导与模型管理”中配置，或切换 Apple Translation）"
            )
        }

        do {
            let output = try await runBridge(runtime: runtime, arguments: ["check"], stdinText: nil)
            guard let json = try JSONSerialization.jsonObject(with: output) as? [String: Any] else {
                return ProviderAvailability(isAvailable: false, summary: "Argos 运行时状态解析失败")
            }
            let ok = json["ok"] as? Bool ?? false
            if !ok {
                let err = json["error"] as? String ?? "Argos Translate 未安装"
                return ProviderAvailability(isAvailable: false, summary: err)
            }
            let rawPairs = json["pairs"] as? [[String]] ?? []
            var pairs: [(LanguageCode, LanguageCode)] = []
            for pair in rawPairs where pair.count == 2 {
                if let src = LanguageCode.from(code: pair[0]),
                   let dst = LanguageCode.from(code: pair[1]) {
                    pairs.append((src, dst))
                }
            }
            if pairs.isEmpty {
                return ProviderAvailability(
                    isAvailable: false,
                    summary: "离线运行时已就绪，但尚未下载语言模型（点击“引导与模型管理”一键下载）",
                    installedPairs: []
                )
            }
            let modeLabel = runtime.isBundledRuntime ? "内置运行时" : "开发运行时"
            let pairText = pairs.map { "\($0.0.rawValue)→\($0.1.rawValue)" }.joined(separator: ", ")
            return ProviderAvailability(
                isAvailable: true,
                summary: "\(modeLabel)就绪，已安装模型: \(pairText)",
                installedPairs: pairs
            )
        } catch {
            return ProviderAvailability(isAvailable: false, summary: "执行 Argos 桥接失败: \(error.localizedDescription)")
        }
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

        guard let runtime = runtimeResolver() else {
            throw TranslationError.providerUnavailable("未找到内置 Argos 离线运行时")
        }

        let start = CFAbsoluteTimeGetCurrent()
        let data = try await runBridge(
            runtime: runtime,
            arguments: ["translate", sourceLanguage.argosCode, targetLanguage.argosCode],
            stdinText: trimmed
        )
        let latencyMs = Int((CFAbsoluteTimeGetCurrent() - start) * 1000.0)

        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw TranslationError.invalidResponse("Argos Bridge 返回非 JSON 内容")
        }

        if let ok = json["ok"] as? Bool, ok, let translated = json["translated_text"] as? String {
            let origLen = json["original_text_length"] as? Int ?? text.count
            let inputLen = json["translation_input_length"] as? Int ?? trimmed.count
            let outputLen = json["translation_output_length"] as? Int ?? translated.count
            let sentenceCount = json["sentence_count"] as? Int ?? 1
            let translatedSentenceCount = json["translated_sentence_count"] as? Int ?? sentenceCount
            let allSucceeded = json["all_segments_succeeded"] as? Bool ?? true

            #if canImport(os)
            Self.logger.notice("TranslationDiag originalTextLength=\(origLen) translationInputLength=\(inputLen) translationOutputLength=\(outputLen) originalLanguage=\(sourceLanguage.rawValue, privacy: .public) targetLanguage=\(targetLanguage.rawValue, privacy: .public) translationEngine=\(self.id, privacy: .public) translationStatus=\(allSucceeded ? "ok" : "incomplete", privacy: .public) sentenceCount=\(sentenceCount) translatedSentenceCount=\(translatedSentenceCount)")
            #endif

            return TranslationResult(
                sourceText: trimmed,
                translatedText: translated,
                sourceLanguage: sourceLanguage,
                targetLanguage: targetLanguage,
                providerID: providerID,
                providerName: displayName,
                modelID: "argos-\(sourceLanguage.argosCode)-\(targetLanguage.argosCode)",
                latencyMs: latencyMs,
                duration: Double(latencyMs) / 1000.0,
                isFallback: false,
                sentenceCount: sentenceCount,
                translatedSentenceCount: translatedSentenceCount,
                allSegmentsSucceeded: allSucceeded
            )
        }

        let errorCode = json["error_code"] as? String ?? ""
        let message = json["error"] as? String ?? "未知错误"
        let sentenceCount = json["sentence_count"] as? Int ?? 0
        let translatedSentenceCount = json["translated_sentence_count"] as? Int ?? 0
        #if canImport(os)
        Self.logger.error("TranslationDiag originalTextLength=\(text.count) translationInputLength=\(trimmed.count) translationOutputLength=0 originalLanguage=\(sourceLanguage.rawValue, privacy: .public) targetLanguage=\(targetLanguage.rawValue, privacy: .public) translationEngine=\(self.id, privacy: .public) translationStatus=failed(\(errorCode, privacy: .public)) sentenceCount=\(sentenceCount) translatedSentenceCount=\(translatedSentenceCount)")
        #endif
        if errorCode == "missing_model" {
            throw TranslationError.missingModel(source: sourceLanguage, target: targetLanguage, detail: message)
        }
        if errorCode == "not_installed" {
            throw TranslationError.providerUnavailable(message)
        }
        throw TranslationError.invalidResponse(message)
    }

    private func runBridge(
        runtime: RuntimeEnvironment,
        arguments: [String],
        stdinText: String?
    ) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: runtime.pythonExecutable)
                process.arguments = ["-B", runtime.bridgeScriptPath] + arguments
                process.environment = runtime.processEnvironment

                let stdoutPipe = Pipe()
                let stderrPipe = Pipe()
                process.standardOutput = stdoutPipe
                process.standardError = stderrPipe

                let stdinPipe = Pipe()
                if stdinText != nil {
                    process.standardInput = stdinPipe
                }

                do {
                    try process.run()
                    let pid = process.processIdentifier
                    self.processLock.lock()
                    self.activeProcesses[pid] = process
                    self.processLock.unlock()
                    defer {
                        self.processLock.lock()
                        self.activeProcesses.removeValue(forKey: pid)
                        self.processLock.unlock()
                    }
                    if let stdinText = stdinText {
                        if let data = stdinText.data(using: .utf8) {
                            stdinPipe.fileHandleForWriting.write(data)
                        }
                        try? stdinPipe.fileHandleForWriting.close()
                    }
                    let outData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
                    let errData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
                    process.waitUntilExit()

                    if outData.isEmpty && process.terminationStatus != 0 {
                        let errStr = String(data: errData, encoding: .utf8) ?? "exit \(process.terminationStatus)"
                        continuation.resume(throwing: TranslationError.providerUnavailable(errStr))
                    } else {
                        continuation.resume(returning: outData)
                    }
                } catch {
                    continuation.resume(throwing: TranslationError.providerUnavailable(error.localizedDescription))
                }
            }
        }
    }
}
