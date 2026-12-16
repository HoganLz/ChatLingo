import Foundation

/// Errors thrown by TranslationProvider implementations.
public enum TranslationError: LocalizedError, Equatable, Sendable {
    case emptyInput
    case sameLanguage(LanguageCode)
    case unsupportedLanguage(LanguageCode)
    case missingModel(source: LanguageCode, target: LanguageCode, detail: String)
    case providerUnavailable(String)
    case providerDisabled(String)
    case missingAPIKey(String)
    case authenticationFailed(String)
    case rateLimited(String)
    case timeout(TimeInterval)
    case outputTruncated(String)
    case incompleteTranslation(String)
    case offlineModeBlocked(String)
    case networkError(String)
    case invalidResponse(String)

    public var errorDescription: String? {
        switch self {
        case .emptyInput:
            return "待翻译文本为空"
        case .sameLanguage(let lang):
            return "原文与目标语言相同（均为 \(lang.shortLabel)），无需翻译"
        case .unsupportedLanguage(let lang):
            return "当前翻译引擎不支持语言: \(lang.displayName)"
        case .missingModel(let source, let target, let detail):
            return "缺少语言模型 (\(source.rawValue) → \(target.rawValue))：\(detail)"
        case .providerUnavailable(let reason):
            return "翻译引擎不可用：\(reason)"
        case .providerDisabled(let name):
            return "翻译引擎已禁用：\(name)"
        case .missingAPIKey(let name):
            return "\(name) 未配置 API Key（请在 AI 设置中配置）"
        case .authenticationFailed(let reason):
            return "API Key 鉴权失败：\(reason)"
        case .rateLimited(let reason):
            return "请求频率受限（429）：\(reason)"
        case .timeout(let seconds):
            return String(format: "在线翻译请求超时（超过 %.1f 秒）", seconds)
        case .outputTruncated(let reason):
            return "模型输出达到长度上限被截断：\(reason)"
        case .incompleteTranslation(let reason):
            return "译文完整性校验未通过：\(reason)"
        case .offlineModeBlocked(let reason):
            return "已开启离线模式，禁止网络请求：\(reason)"
        case .networkError(let reason):
            return "网络翻译请求失败：\(reason)"
        case .invalidResponse(let reason):
            return "翻译服务返回异常：\(reason)"
        }
    }
}

/// Availability diagnostic returned by a provider.
public struct ProviderAvailability: Equatable, Sendable {
    public let isAvailable: Bool
    public let summary: String
    public let installedPairs: [(LanguageCode, LanguageCode)]

    public init(
        isAvailable: Bool,
        summary: String,
        installedPairs: [(LanguageCode, LanguageCode)] = []
    ) {
        self.isAvailable = isAvailable
        self.summary = summary
        self.installedPairs = installedPairs
    }

    public static func == (lhs: ProviderAvailability, rhs: ProviderAvailability) -> Bool {
        guard lhs.isAvailable == rhs.isAvailable,
              lhs.summary == rhs.summary,
              lhs.installedPairs.count == rhs.installedPairs.count else {
            return false
        }
        for (l, r) in zip(lhs.installedPairs, rhs.installedPairs) {
            if l.0 != r.0 || l.1 != r.1 { return false }
        }
        return true
    }
}

