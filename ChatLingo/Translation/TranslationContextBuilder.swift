import Foundation
import ChatLingoShared

/// Builds compact, privacy-safe conversational context for semantic AI translation.
/// Rules enforced:
/// - Never uploads full chat history (strictly bounded to 0..5 recent messages, default 3).
/// - Never sends phone numbers, email addresses, or personal contact profile metadata.
/// - Limits individual message and total context character counts to control latency and cost.
public enum TranslationContextBuilder {
    public static let maxSingleMessageChars = 240
    public static let maxTotalContextChars = 650

    /// Redacts phone numbers (international or spaced digit sequences like WhatsApp AX "+ 8 6,1 7 7...")
    /// and email addresses so personal identifiers are never transmitted to AI models.
    public static func sanitizeSensitiveText(_ input: String) -> String {
        var text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return "" }

        // Redact email addresses
        if let emailRegex = try? NSRegularExpression(pattern: #"[A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,}"#, options: []) {
            text = emailRegex.stringByReplacingMatches(
                in: text,
                range: NSRange(text.startIndex..., in: text),
                withTemplate: "[email]"
            )
        }

        // Redact international / formatted phone numbers (e.g. +86 138-0013-8000, +94 77 123 4567, + 8 6,1 7 7,...)
        if let phoneRegex = try? NSRegularExpression(pattern: #"(?:\+\s?\d[\d\s,\-\(\)]{6,22}\d|\b0?\d{2,4}[\-\s]\d{3,4}[\-\s]\d{3,4}\b|\b1[3-9]\d{9}\b)"#, options: []) {
            text = phoneRegex.stringByReplacingMatches(
                in: text,
                range: NSRange(text.startIndex..., in: text),
                withTemplate: "[phone]"
            )
        }

        return text
    }

    /// Converts raw WhatsApp sender metadata into a privacy-safe conversational role label
    /// without leaking phone numbers or personal profile details.
    public static func sanitizeSenderLabel(
        senderName: String?,
        direction: MessageDirection,
        chatType: TranslationChatType,
        participantAliases: inout [String: String]
    ) -> String {
        if direction == .outgoing {
            return "Me"
        }
        guard chatType == .group else {
            return "Other"
        }
        let raw = (senderName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else {
            return "Participant"
        }
        // If sender looks like a phone number or has >= 6 digits, anonymize deterministically per request
        let digitCount = raw.unicodeScalars.filter { CharacterSet.decimalDigits.contains($0) }.count
        if raw.hasPrefix("+") || digitCount >= 6 {
            if let existing = participantAliases[raw] {
                return existing
            }
            let alias = "Participant \(participantAliases.count + 1)"
            participantAliases[raw] = alias
            return alias
        }
        // Keep short non-PII display alias (capped at 24 chars) for group disambiguation
        let clean = sanitizeSensitiveText(raw)
        if clean.isEmpty || clean.contains("[phone]") || clean.contains("[email]") {
            if let existing = participantAliases[raw] {
                return existing
            }
            let alias = "Participant \(participantAliases.count + 1)"
            participantAliases[raw] = alias
            return alias
        }
        return String(clean.prefix(24))
    }

    /// Infers chat type (`.group` vs `.direct`) from observed messages when explicit metadata is absent.
    public static func inferChatType(from messages: [WhatsAppMessage], currentMessage: WhatsAppMessage? = nil) -> TranslationChatType {
        let all = currentMessage.map { messages + [$0] } ?? messages
        let distinctSenders = Set(all.compactMap { msg -> String? in
            guard msg.direction == .incoming, let s = msg.senderName?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else {
                return nil
            }
            return s
        })
        if distinctSenders.count >= 2 {
            return .group
        }
        if all.contains(where: { $0.direction == .incoming && ($0.senderName?.isEmpty == false) }) {
            return .group
        }
        return .direct
    }

    /// Builds a bounded `TranslationContext` from recent messages in the SAME conversation.
    public static func build(
        currentMessageID: String? = nil,
        currentDirection: MessageDirection,
        currentSenderName: String? = nil,
        recentConversationMessages: [WhatsAppMessage],
        chatType: TranslationChatType? = nil,
        maxMessages: Int = 3,
        style: TranslationStyle = .natural,
        customGlossary: [String: String] = [:]
    ) -> TranslationContext {
        let limit = min(max(maxMessages, 0), 5)
        let resolvedChatType = chatType ?? inferChatType(from: recentConversationMessages)
        var aliases: [String: String] = [:]

        let currentLabel = sanitizeSenderLabel(
            senderName: currentSenderName,
            direction: currentDirection,
            chatType: resolvedChatType,
            participantAliases: &aliases
        )

        guard limit > 0, !recentConversationMessages.isEmpty else {
            return TranslationContext(
                chatType: resolvedChatType,
                currentSenderLabel: currentLabel,
                direction: currentDirection,
                recentMessages: [],
                style: style,
                customGlossary: customGlossary
            )
        }

        // Filter to messages preceding the current message (never include the current message itself)
        let preceding: [WhatsAppMessage]
        if let mid = currentMessageID,
           let idx = recentConversationMessages.lastIndex(where: { $0.fingerprint == mid }) {
            preceding = Array(recentConversationMessages[..<idx])
        } else {
            preceding = recentConversationMessages.filter { $0.fingerprint != currentMessageID }
        }

        let tail = preceding.suffix(limit)
        var built: [TranslationContextMessage] = []
        var usedChars = 0

        for msg in tail {
            let sanitized = sanitizeSensitiveText(msg.text)
            guard !sanitized.isEmpty else { continue }
            let clipped = sanitized.count > maxSingleMessageChars
                ? String(sanitized.prefix(maxSingleMessageChars)) + "…"
                : sanitized
            if usedChars + clipped.count > maxTotalContextChars {
                let remaining = maxTotalContextChars - usedChars
                if remaining >= 24 {
                    let label = sanitizeSenderLabel(
                        senderName: msg.senderName,
                        direction: msg.direction,
                        chatType: resolvedChatType,
                        participantAliases: &aliases
                    )
                    built.append(TranslationContextMessage(
                        senderLabel: label,
                        direction: msg.direction,
                        text: String(clipped.prefix(remaining)) + "…"
                    ))
                }
                break
            }
            let label = sanitizeSenderLabel(
                senderName: msg.senderName,
                direction: msg.direction,
                chatType: resolvedChatType,
                participantAliases: &aliases
            )
            built.append(TranslationContextMessage(
                senderLabel: label,
                direction: msg.direction,
                text: clipped
            ))
            usedChars += clipped.count
        }

        return TranslationContext(
            chatType: resolvedChatType,
            currentSenderLabel: currentLabel,
            direction: currentDirection,
            recentMessages: built,
            style: style,
            customGlossary: customGlossary
        )
    }
}
