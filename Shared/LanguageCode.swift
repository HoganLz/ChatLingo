import Foundation

/// Unified language codes supported or reserved by ChatLingo.
public enum LanguageCode: String, CaseIterable, Codable, Identifiable, Sendable {
    case zhCN = "zh-CN"
    case en = "en"
    case ja = "ja"
    case ko = "ko"
    case si = "si"
    case ta = "ta"

    public var id: String { rawValue }

    /// Chinese display name for UI.
    public var displayName: String {
        switch self {
        case .zhCN: return "简体中文 (zh-CN)"
        case .en: return "英语 (en)"
        case .ja: return "日语 (ja)"
        case .ko: return "韩语 (ko)"
        case .si: return "僧伽罗语 (si)"
        case .ta: return "泰米尔语 (ta)"
        }
    }

    /// Short badge label for overlay pill.
    public var shortLabel: String {
        switch self {
        case .zhCN: return "中文"
        case .en: return "EN"
        case .ja: return "日本語"
        case .ko: return "한국어"
        case .si: return "සිංහල"
        case .ta: return "தமிழ்"
        }
    }

    /// Code expected by Argos Translate / LibreTranslate (ISO 639-1; zh for Chinese).
    public var argosCode: String {
        switch self {
        case .zhCN: return "zh"
        case .en: return "en"
        case .ja: return "ja"
        case .ko: return "ko"
        case .si: return "si"
        case .ta: return "ta"
        }
    }

    /// Maps an arbitrary ISO code string to LanguageCode.
    public static func from(code: String) -> LanguageCode? {
        let normalized = code.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch normalized {
        case "zh", "zh-cn", "zh_cn", "zh-hans", "zh-hant", "zh-tw":
            return .zhCN
        case "en", "en-us", "en-gb":
            return .en
        case "ja", "jp":
            return .ja
        case "ko", "kr":
            return .ko
        case "si", "si-lk":
            return .si
        case "ta", "ta-in", "ta-lk":
            return .ta
        default:
            return nil
        }
    }
}


public extension LanguageCode {
    /// 翻译提示词中使用的英文语言名称。
    var englishName: String {
        switch self {
        case .zhCN: return "Simplified Chinese"
        case .en: return "English"
        case .ja: return "Japanese"
        case .ko: return "Korean"
        case .si: return "Sinhala"
        case .ta: return "Tamil"
        }
    }
}
