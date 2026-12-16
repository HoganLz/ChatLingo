import Foundation
import CoreFoundation
#if canImport(NaturalLanguage)
import NaturalLanguage
#endif

#if canImport(NaturalLanguage)
public extension LanguageCode {
    /// Maps Apple NaturalLanguage NLLanguage to LanguageCode.
    static func from(nlLanguage: NLLanguage) -> LanguageCode? {
        switch nlLanguage {
        case .simplifiedChinese, .traditionalChinese:
            return .zhCN
        case .english:
            return .en
        case .japanese:
            return .ja
        case .korean:
            return .ko
        case .sinhalese:
            return .si
        case .tamil:
            return .ta
        default:
            return nil
        }
    }

}
#endif

/// Explicit separation of translation responsibilities (P5):
/// incoming reference, outgoing reference, and outgoing auto-send replacement must never be conflated.
public enum TranslationRole: String, Codable, Equatable, Sendable {
    case incomingTranslation
    case outgoingReferenceTranslation
    case outgoingAutoSendTranslation
}

/// Structured language detection output with confidence and translatability gating.
public struct LanguageDetectionResult: Equatable, Sendable {
    public let language: LanguageCode?
    public let confidence: Double
    public let isTranslatable: Bool

    public init(language: LanguageCode?, confidence: Double, isTranslatable: Bool) {
        self.language = language
        self.confidence = confidence
        self.isTranslatable = isTranslatable
    }
}

/// 离线语言识别；在支持时结合系统语言识别，其余平台使用文字规则。
public enum OfflineLanguageDetector {
    private static let shortEnglishTokens: Set<String> = [
        "ok", "okay", "yes", "no", "hi", "hey", "hello", "bye", "thx", "thanks",
        "sure", "done", "cool", "good", "fine", "great", "nice", "please", "pls",
        "sorry", "welcome", "yep", "nope", "lol", "omg", "brb", "asap", "fyi", "np"
    ]

    /// Strips URLs, @mentions, and pure punctuation before inspecting script & language ratios.
    private static func stripNonLinguisticNoise(_ text: String) -> String {
        var s = text
        if let urlRegex = try? NSRegularExpression(pattern: #"https?://\S+"#, options: [.caseInsensitive]) {
            s = urlRegex.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: " ")
        }
        if let mentionRegex = try? NSRegularExpression(pattern: #"@~?[\w.\-+]+"#, options: []) {
            s = mentionRegex.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: " ")
        }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public static func detectWithConfidence(_ text: String) -> LanguageDetectionResult {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return LanguageDetectionResult(language: nil, confidence: 0.0, isTranslatable: false)
        }

        let cleaned = stripNonLinguisticNoise(trimmed)
        guard !cleaned.isEmpty else {
            return LanguageDetectionResult(language: nil, confidence: 0.0, isTranslatable: false)
        }

        // Script counts across linguistic characters
        var sinhalaCount = 0
        var tamilCount = 0
        var hangulCount = 0
        var kanaCount = 0
        var cjkCount = 0
        var latinCount = 0
        var letterCount = 0

        for scalar in cleaned.unicodeScalars {
            if CharacterSet.letters.contains(scalar) {
                letterCount += 1
            }
            switch scalar.value {
            case 0x0D80...0x0DFF: sinhalaCount += 1
            case 0x0B80...0x0BFF: tamilCount += 1
            case 0xAC00...0xD7AF, 0x1100...0x11FF: hangulCount += 1
            case 0x3040...0x309F, 0x30A0...0x30FF: kanaCount += 1
            case 0x4E00...0x9FFF, 0x3400...0x4DBF: cjkCount += 1
            case 0x0041...0x005A, 0x0061...0x007A: latinCount += 1
            default: break
            }
        }

        // Pure numbers, emoji, punctuation -> NOT translatable
        guard letterCount > 0 else {
            return LanguageDetectionResult(language: nil, confidence: 0.0, isTranslatable: false)
        }

        // Unambiguous non-Latin scripts
        if sinhalaCount > 0 && sinhalaCount >= cjkCount && sinhalaCount >= tamilCount {
            return LanguageDetectionResult(language: .si, confidence: 0.96, isTranslatable: true)
        }
        if tamilCount > 0 && tamilCount >= cjkCount {
            return LanguageDetectionResult(language: .ta, confidence: 0.96, isTranslatable: true)
        }
        if hangulCount > 0 && hangulCount >= cjkCount {
            return LanguageDetectionResult(language: .ko, confidence: 0.95, isTranslatable: true)
        }
        if kanaCount > 0 {
            return LanguageDetectionResult(language: .ja, confidence: 0.95, isTranslatable: true)
        }

        // Known short English words ("OK", "Yes", "No", "Hi", etc.)
        let normalizedWord = cleaned.lowercased().trimmingCharacters(in: CharacterSet.punctuationCharacters.union(.whitespacesAndNewlines))
        if shortEnglishTokens.contains(normalizedWord) {
            return LanguageDetectionResult(language: .en, confidence: 0.95, isTranslatable: true)
        }

#if canImport(NaturalLanguage)
        // NLLanguageRecognizer with confidence hypotheses
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(cleaned)
        let hypotheses = recognizer.languageHypotheses(withMaximum: 3)
        let topPair = hypotheses.max(by: { $0.value < $1.value })
        let nlLang = topPair.flatMap { LanguageCode.from(nlLanguage: $0.key) }
        let nlConfidence = topPair?.value ?? 0.0

#else
        let nlLang: LanguageCode? = nil
        let nlConfidence = 0.0
#endif

        // Mixed CJK + Latin: determine dominant language by combined script weight + NL signal
        if cjkCount > 0 && latinCount > 0 {
            let total = Double(cjkCount + latinCount)
            // CJK characters carry higher semantic weight per character than Latin letters (~2.5x)
            let weightedCJK = Double(cjkCount) * 2.5
            let cjkWeightRatio = weightedCJK / (weightedCJK + Double(latinCount))
            if nlLang == .zhCN && nlConfidence >= 0.50 {
                return LanguageDetectionResult(language: .zhCN, confidence: max(nlConfidence, cjkWeightRatio), isTranslatable: true)
            }
            if cjkWeightRatio >= 0.55 {
                return LanguageDetectionResult(language: .zhCN, confidence: min(0.92, cjkWeightRatio), isTranslatable: true)
            }
            if Double(latinCount) / total >= 0.70 {
                return LanguageDetectionResult(language: nlLang ?? .en, confidence: max(nlConfidence, 0.75), isTranslatable: true)
            }
        }

        // Pure CJK
        if cjkCount > 0 && latinCount == 0 {
            let conf = (nlLang == .zhCN) ? max(nlConfidence, 0.90) : 0.88
            return LanguageDetectionResult(language: .zhCN, confidence: conf, isTranslatable: true)
        }

        // Pure Latin / alphabetic text
        if let mapped = nlLang, nlConfidence >= 0.55 {
            return LanguageDetectionResult(language: mapped, confidence: nlConfidence, isTranslatable: true)
        }

        // Short ASCII English words (e.g. 2+ letters) where NLRecognizer returned low confidence
        if latinCount >= 2 && cjkCount == 0 {
            let words = cleaned.split(whereSeparator: { $0.isWhitespace })
            if words.count >= 2 || latinCount >= 4 {
                return LanguageDetectionResult(language: .en, confidence: 0.70, isTranslatable: true)
            }
        }

        // Low confidence: do NOT blindly translate
        return LanguageDetectionResult(language: nil, confidence: nlConfidence, isTranslatable: false)
    }

    public static func detect(_ text: String) -> LanguageCode? {
        return detectWithConfidence(text).language
    }
}

/// High-level language detection facade used by TranslationCoordinator and TranslationRouter.
/// 优先使用本地识别；置信度不足时允许交由在线翻译引擎判断。
public enum LanguageDetector {
    public struct Analysis: Equatable, Sendable {
        public let language: LanguageCode?
        public let confidence: Double
        public let isTranslatable: Bool
        public let shouldDelegateToOnlineProvider: Bool
        public let durationMs: Double

        public init(
            language: LanguageCode?,
            confidence: Double,
            isTranslatable: Bool,
            shouldDelegateToOnlineProvider: Bool,
            durationMs: Double
        ) {
            self.language = language
            self.confidence = confidence
            self.isTranslatable = isTranslatable
            self.shouldDelegateToOnlineProvider = shouldDelegateToOnlineProvider
            self.durationMs = durationMs
        }
    }

    public static func analyze(_ text: String) -> Analysis {
        let start = CFAbsoluteTimeGetCurrent()
        let result = OfflineLanguageDetector.detectWithConfidence(text)
        let elapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1000.0

        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasLetters = trimmed.unicodeScalars.contains { CharacterSet.letters.contains($0) }

        if result.isTranslatable, let lang = result.language, result.confidence >= 0.55 {
            return Analysis(
                language: lang,
                confidence: result.confidence,
                isTranslatable: true,
                shouldDelegateToOnlineProvider: false,
                durationMs: elapsedMs
            )
        }

        // Low confidence on alphabetic text: do NOT guess locally; allow online provider to resolve if enabled.
        if hasLetters && trimmed.count >= 2 {
            return Analysis(
                language: result.language,
                confidence: result.confidence,
                isTranslatable: true,
                shouldDelegateToOnlineProvider: true,
                durationMs: elapsedMs
            )
        }

        return Analysis(
            language: nil,
            confidence: 0.0,
            isTranslatable: false,
            shouldDelegateToOnlineProvider: false,
            durationMs: elapsedMs
        )
    }
}
