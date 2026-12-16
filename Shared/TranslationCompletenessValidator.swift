import Foundation

/// Validates translation completeness locally without naive character-length ratios or a second AI call.
public enum TranslationCompletenessValidator {
    public enum Verdict: Equatable, Sendable {
        case complete
        case incomplete(reason: String)
    }

    private static let explanationPrefixes: [String] = [
        "here is the translation",
        "here's the translation",
        "the translation is",
        "translated text:",
        "translation:",
        "note: i ",
        "i cannot translate",
        "i can't translate",
        "as an ai",
        "以下是翻译",
        "翻译如下",
        "译文如下",
        "抱歉，我无法"
    ]

    public static func validateBeforeSend(originalDraft: String, result: TranslationResult) -> Verdict {
        validateTranslation(originalText: originalDraft, result: result)
    }

    public static func validateTranslation(originalText: String, result: TranslationResult) -> Verdict {
        let origTrimmed = originalText.trimmingCharacters(in: .whitespacesAndNewlines)
        let transTrimmed = result.translatedText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !transTrimmed.isEmpty else {
            return .incomplete(reason: "译文为空")
        }
        guard result.allSegmentsSucceeded else {
            return .incomplete(reason: "存在未成功翻译的分段")
        }
        guard result.sentenceCount > 0, result.translatedSentenceCount == result.sentenceCount else {
            return .incomplete(reason: "分段翻译数量不完整 (\(result.translatedSentenceCount)/\(result.sentenceCount))")
        }

        // 1. Check multi-paragraph preservation
        let origNonEmptyParas = origTrimmed
            .components(separatedBy: "\n")
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .count
        let transNonEmptyParas = transTrimmed
            .components(separatedBy: "\n")
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .count
        if origNonEmptyParas >= 2 && transNonEmptyParas < origNonEmptyParas {
            return .incomplete(reason: "多段文本译文缺失段落 (\(transNonEmptyParas)/\(origNonEmptyParas))")
        }

        // 2. Check model explanation / refusal instead of translation
        let lowered = transTrimmed.lowercased()
        for prefix in explanationPrefixes {
            if lowered.hasPrefix(prefix) {
                return .incomplete(reason: "模型返回了说明性文本而非纯译文")
            }
        }

        // 3. Check obvious truncation (unclosed code fence or abrupt ellipsis not present in original)
        if transTrimmed.contains("```") && !origTrimmed.contains("```") {
            return .incomplete(reason: "译文包含异常代码块标记")
        }
        if (transTrimmed.hasSuffix("...") || transTrimmed.hasSuffix("……"))
            && !(origTrimmed.hasSuffix("...") || origTrimmed.hasSuffix("……") || origTrimmed.hasSuffix("…"))
            && origTrimmed.count >= 25 {
            return .incomplete(reason: "译文疑似被截断")
        }

        // 4. Check numeric / amount / date preservation (digits normalized by removing thousands commas)
        let origNumbers = extractSignificantNumericTokens(from: origTrimmed)
        if !origNumbers.isEmpty {
            let transNormalized = transTrimmed.replacingOccurrences(of: ",", with: "")
            let transNumbers = Set(extractSignificantNumericTokens(from: transTrimmed))
            var missingNumbers: [String] = []
            for num in origNumbers {
                if !transNumbers.contains(num) && !transNormalized.contains(num) {
                    missingNumbers.append(num)
                }
            }
            if !missingNumbers.isEmpty {
                return .incomplete(reason: "译文关键数字/金额/日期发生缺失或异常变化 (\(missingNumbers.prefix(3).joined(separator: ", ")))")
            }
        }

        // 5. Check multi-sentence loss when source has >= 4 distinct sentences and translation collapses into 1 tiny fragment
        let origSentenceEnds = countSentenceBoundaries(in: origTrimmed)
        let transSentenceEnds = countSentenceBoundaries(in: transTrimmed)
        if origSentenceEnds >= 4 && transSentenceEnds <= 1 && origNonEmptyParas == 1 && transTrimmed.count < 20 {
            return .incomplete(reason: "多句长文本疑似遗漏句子")
        }

        return .complete
    }

    /// Extracts significant numeric tokens (amounts, dates, ports, IDs, percentages) normalized without thousands separators.
    public static func extractSignificantNumericTokens(from text: String) -> [String] {
        // Match dates like 2026-12-15, decimals/amounts like 1,250.50, or standalone numbers >= 2 digits
        let pattern = #"(?:\d{4}[-/]\d{1,2}[-/]\d{1,2}|\d{1,3}(?:,\d{3})+(?:\.\d+)?|\d+\.\d+|\d{2,})"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else { return [] }
        let nsRange = NSRange(text.startIndex..., in: text)
        let matches = regex.matches(in: text, options: [], range: nsRange)
        var result: [String] = []
        var seen = Set<String>()
        for match in matches {
            guard let range = Range(match.range, in: text) else { continue }
            let raw = String(text[range])
            let normalized = raw.replacingOccurrences(of: ",", with: "")
            // If it's a date like 2026-12-15, check year/month/day components are present even if formatted as 2026年12月15日
            if normalized.contains("-") || normalized.contains("/") {
                let parts = normalized.split(whereSeparator: { $0 == "-" || $0 == "/" }).map(String.init)
                for p in parts where !p.isEmpty {
                    let trimmedPart = p.hasPrefix("0") && p.count == 2 ? String(p.dropFirst()) : p
                    if seen.insert(trimmedPart).inserted {
                        result.append(trimmedPart)
                    }
                }
            } else if seen.insert(normalized).inserted {
                result.append(normalized)
            }
        }
        return result
    }

    private static func countSentenceBoundaries(in text: String) -> Int {
        let terminators: Set<Character> = [".", "!", "?", "。", "！", "？", ";", "；"]
        var count = 0
        var prevWasTerminator = false
        for ch in text {
            if terminators.contains(ch) {
                if !prevWasTerminator {
                    count += 1
                    prevWasTerminator = true
                }
            } else {
                prevWasTerminator = false
            }
        }
        return count
    }
}

