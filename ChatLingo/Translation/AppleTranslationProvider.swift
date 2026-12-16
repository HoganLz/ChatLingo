import Foundation
import ChatLingoShared
#if canImport(Translation)
import Translation
#endif

/// System translation provider backed by Apple's Translation framework on macOS 15+.
/// Only translates when the system reports the language pair is actually installed/supported.
public final class AppleTranslationProvider: TranslationProvider, @unchecked Sendable {
    public let id = "apple"
    public let displayName = "Apple Translation (系统)"
    public let isOfflineCapable = true

    /// Languages with valid Apple Translation locales on macOS 15+.
    /// Sinhala (si) and Tamil (ta) are excluded so we never pass invalid locales to Apple's API.
    public static let appleSupportedLanguages: Set<LanguageCode> = [.zhCN, .en, .ja, .ko]

    public init() {}

    public func detectLanguage(text: String) async -> LanguageCode? {
        OfflineLanguageDetector.detect(text)
    }

    public func supportedLanguages() async -> [LanguageCode] {
        let availability = await checkAvailability()
        var langs = Set<LanguageCode>()
        for (src, dst) in availability.installedPairs {
            langs.insert(src)
            langs.insert(dst)
        }
        return LanguageCode.allCases.filter { langs.contains($0) }
    }

    /// Returns true only on macOS 26.0+ where headless TranslationSession(installedSource:target:) is supported.
    public static var isRuntimeSupportedOnCurrentOS: Bool {
        if #available(macOS 26.0, *) {
            return true
        }
        return false
    }

    public func checkAvailability() async -> ProviderAvailability {
        #if canImport(Translation)
        guard #available(macOS 26.0, *) else {
            return ProviderAvailability(
                isAvailable: false,
                summary: "当前 macOS 15 不支持无界面 Apple TranslationSession（需 macOS 26+），将自动使用 Argos 本地离线翻译"
            )
        }
        let checker = LanguageAvailability()
            var installedPairs: [(LanguageCode, LanguageCode)] = []
            var supportedButNotInstalled: [String] = []

            // Only probe Apple-supported locales (never pass si/ta which trigger invalid locale errors)
            let probePairs: [(LanguageCode, LanguageCode)] = [
                (.en, .zhCN),
                (.zhCN, .en),
                (.ja, .zhCN),
                (.zhCN, .ja),
                (.ko, .zhCN),
                (.zhCN, .ko)
            ]

            for (src, dst) in probePairs {
                let status = await checker.status(
                    from: localeLanguage(for: src),
                    to: localeLanguage(for: dst)
                )
                switch status {
                case .installed:
                    installedPairs.append((src, dst))
                case .supported:
                    supportedButNotInstalled.append("\(src.rawValue)→\(dst.rawValue)")
                case .unsupported:
                    break
                @unknown default:
                    break
                }
            }

            if !installedPairs.isEmpty {
                let installedStr = installedPairs.map { "\($0.0.rawValue)→\($0.1.rawValue)" }.joined(separator: ", ")
                return ProviderAvailability(
                    isAvailable: true,
                    summary: "已安装系统离线语言包: \(installedStr)",
                    installedPairs: installedPairs
                )
            }
            if !supportedButNotInstalled.isEmpty {
                return ProviderAvailability(
                    isAvailable: false,
                    summary: "macOS 支持但尚未下载离线语言包 (\(supportedButNotInstalled.joined(separator: ", ")))，请在 系统设置 → 通用 → 语言与地区 → 翻译语言 中下载"
                )
            }
            return ProviderAvailability(isAvailable: false, summary: "当前 macOS 系统未检测到可用的 Apple Translation 语言包")
        #else
        return ProviderAvailability(isAvailable: false, summary: "当前 SDK 不支持 Apple Translation 框架")
        #endif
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

        guard Self.appleSupportedLanguages.contains(sourceLanguage) else {
            throw TranslationError.unsupportedLanguage(sourceLanguage)
        }
        guard Self.appleSupportedLanguages.contains(targetLanguage) else {
            throw TranslationError.unsupportedLanguage(targetLanguage)
        }

        #if canImport(Translation)
        guard #available(macOS 26.0, *) else {
            throw TranslationError.providerUnavailable(
                "当前 macOS 15 不支持 Apple TranslationSession.init(installedSource:target:)（需 macOS 26+）"
            )
        }
        let srcLocale = localeLanguage(for: sourceLanguage)
        let dstLocale = localeLanguage(for: targetLanguage)
        let status = await LanguageAvailability().status(from: srcLocale, to: dstLocale)

        switch status {
        case .unsupported:
            throw TranslationError.unsupportedLanguage(sourceLanguage)
        case .supported:
            throw TranslationError.missingModel(
                source: sourceLanguage,
                target: targetLanguage,
                detail: "macOS 系统尚未下载该离线翻译语言包，请在“系统设置 → 通用 → 语言与地区 → 翻译语言”中下载后重试"
            )
        case .installed:
            let start = CFAbsoluteTimeGetCurrent()
            let session = TranslationSession(installedSource: srcLocale, target: dstLocale)
            do {
                let response = try await session.translate(trimmed)
                let latencyMs = Int((CFAbsoluteTimeGetCurrent() - start) * 1000.0)
                return TranslationResult(
                    sourceText: trimmed,
                    translatedText: response.targetText,
                    sourceLanguage: sourceLanguage,
                    targetLanguage: targetLanguage,
                    providerID: id,
                    providerName: displayName,
                    latencyMs: latencyMs
                )
            } catch {
                throw TranslationError.providerUnavailable("Apple Translation 调用失败: \(error.localizedDescription)")
            }
        @unknown default:
            throw TranslationError.providerUnavailable("未知的 Apple Translation 状态")
        }
        #else
        throw TranslationError.providerUnavailable("当前系统不支持 Apple Translation 框架")
        #endif
    }

    private func localeLanguage(for code: LanguageCode) -> Locale.Language {
        switch code {
        case .zhCN: return Locale.Language(identifier: "zh-Hans")
        case .en: return Locale.Language(identifier: "en")
        case .ja: return Locale.Language(identifier: "ja")
        case .ko: return Locale.Language(identifier: "ko")
        case .si: return Locale.Language(identifier: "si")
        case .ta: return Locale.Language(identifier: "ta")
        }
    }
}
