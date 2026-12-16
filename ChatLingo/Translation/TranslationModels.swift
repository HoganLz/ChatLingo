import Foundation
import ChatLingoShared

public extension TranslationContext {
    /// Deterministic hash representing only context factors that affect semantic output.
    var contextHash: String {
        var parts: [String] = [
            chatType.rawValue,
            currentSenderLabel ?? "",
            direction.rawValue,
            style.rawValue
        ]
        for msg in recentMessages {
            parts.append("\(msg.direction.rawValue)|\(msg.senderLabel)|\(msg.text)")
        }
        if !customGlossary.isEmpty {
            let sorted = customGlossary.sorted { $0.key < $1.key }
            for (k, v) in sorted {
                parts.append("g:\(k)=\(v)")
            }
        }
        return WhatsAppMessage.sha256Hex(parts.joined(separator: "\n"))
    }
}
