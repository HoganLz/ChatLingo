import Foundation
import AppKit
import ApplicationServices
import ChatLingoShared

/// Snapshot of the currently active WhatsApp Desktop chat window via macOS Accessibility API.
public struct WhatsAppSnapshot: Sendable {
    public let isRunning: Bool
    public let isAccessibilityTrusted: Bool
    public let bundleIdentifier: String?
    /// Stable conversation identifier derived from WhatsApp chat container, header, and window context.
    public let conversationID: String?
    public let contactName: String?
    public let messages: [WhatsAppMessage]
    public let directionReliable: Bool
    public let inputDraftText: String?
    public let selectedText: String?
    public let hasInputElement: Bool
    public let composerFrame: CGRect
    public let sendButtonFrame: CGRect
    public let windowFrame: CGRect
    public let messagesViewportFrame: CGRect
    public let diagnosticNote: String
    /// 所有消息气泡的屏幕范围，包括没有可翻译文字的图片和其他媒体。
    public let messageBubbleFrames: [CGRect]

    public init(
        isRunning: Bool,
        isAccessibilityTrusted: Bool,
        bundleIdentifier: String?,
        conversationID: String? = nil,
        contactName: String?,
        messages: [WhatsAppMessage],
        directionReliable: Bool,
        inputDraftText: String?,
        selectedText: String?,
        hasInputElement: Bool,
        composerFrame: CGRect = .zero,
        sendButtonFrame: CGRect = .zero,
        windowFrame: CGRect = .zero,
        messagesViewportFrame: CGRect = .zero,
        diagnosticNote: String,
        messageBubbleFrames: [CGRect] = []
    ) {
        self.isRunning = isRunning
        self.isAccessibilityTrusted = isAccessibilityTrusted
        self.bundleIdentifier = bundleIdentifier
        self.conversationID = conversationID
        self.contactName = contactName
        self.messages = messages
        self.directionReliable = directionReliable
        self.inputDraftText = inputDraftText
        self.selectedText = selectedText
        self.hasInputElement = hasInputElement
        self.composerFrame = composerFrame
        self.sendButtonFrame = sendButtonFrame
        self.windowFrame = windowFrame
        self.messagesViewportFrame = messagesViewportFrame
        self.diagnosticNote = diagnosticNote
        self.messageBubbleFrames = messageBubbleFrames
    }
}

/// Inspects WhatsApp Desktop's live Accessibility tree without accessing private databases or keylogging.
public final class WhatsAppInspector: @unchecked Sendable {
    public init() {}

    public func captureSnapshot() -> WhatsAppSnapshot {
        let trusted = AccessibilityHelper.isAccessibilityTrusted(prompt: false)
        guard let wa = AccessibilityHelper.findRunningWhatsApp() else {
            return WhatsAppSnapshot(
                isRunning: false,
                isAccessibilityTrusted: trusted,
                bundleIdentifier: AccessibilityHelper.discoverInstalledWhatsAppBundleID(),
                contactName: nil,
                messages: [],
                directionReliable: false,
                inputDraftText: nil,
                selectedText: nil,
                hasInputElement: false,
                diagnosticNote: "WhatsApp 未运行"
            )
        }

        guard trusted else {
            return WhatsAppSnapshot(
                isRunning: true,
                isAccessibilityTrusted: false,
                bundleIdentifier: wa.bundleIdentifier,
                contactName: nil,
                messages: [],
                directionReliable: false,
                inputDraftText: nil,
                selectedText: nil,
                hasInputElement: false,
                diagnosticNote: "未授予辅助功能权限，请在 系统设置 → 隐私与安全性 → 辅助功能 中允许 ChatLingo"
            )
        }

        let (_, maybeWindow) = AccessibilityHelper.mainWindow(for: wa.processIdentifier)
        guard let window = maybeWindow else {
            return WhatsAppSnapshot(
                isRunning: true,
                isAccessibilityTrusted: true,
                bundleIdentifier: wa.bundleIdentifier,
                contactName: nil,
                messages: [],
                directionReliable: false,
                inputDraftText: nil,
                selectedText: nil,
                hasInputElement: false,
                diagnosticNote: "无法获取 WhatsApp 主窗口（可能已最小化或隐藏）"
            )
        }

        let windowFrame = AccessibilityHelper.copyFrame(window) ?? .zero
        let windowTitle = Self.sanitizeAXString(AccessibilityHelper.copyStringAttribute(window, attribute: kAXTitleAttribute) ?? "")
        let extracted = extractChatComponents(from: window, windowFrame: windowFrame, bundleID: wa.bundleIdentifier, windowTitle: windowTitle)

        return WhatsAppSnapshot(
            isRunning: true,
            isAccessibilityTrusted: true,
            bundleIdentifier: wa.bundleIdentifier,
            conversationID: extracted.conversationID,
            contactName: extracted.contactName,
            messages: extracted.messages,
            directionReliable: extracted.directionReliable,
            inputDraftText: extracted.inputDraftText,
            selectedText: extracted.selectedText,
            hasInputElement: extracted.inputElement != nil,
            composerFrame: extracted.composerFrame,
            sendButtonFrame: extracted.sendButtonFrame,
            windowFrame: windowFrame,
            messagesViewportFrame: extracted.messagesViewportFrame,
            diagnosticNote: extracted.note,
            messageBubbleFrames: extracted.messageBubbleFrames
        )
    }

    /// Reads the current selected text or draft from WhatsApp's composer input box.
    public func readComposerText() -> (selectedText: String?, draftText: String?, contactName: String?) {
        let snapshot = captureSnapshot()
        return (snapshot.selectedText, snapshot.inputDraftText, snapshot.contactName)
    }

    /// Ultra-fast (<2ms) read of WhatsApp's currently focused composer text for CGEventTap Enter interception,
    /// avoiding a full 2500-node AX tree walk inside the event tap callback.
    public func readFocusedComposerFast(waPID: pid_t) -> (draft: String?, isComposerFocused: Bool) {
        let appElem = AXUIElementCreateApplication(waPID)
        var focusedRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appElem, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
              let focused = focusedRef else {
            return (nil, false)
        }
        let elem = focused as! AXUIElement
        let role = AccessibilityHelper.copyStringAttribute(elem, attribute: kAXRoleAttribute) ?? ""
        let ident = AccessibilityHelper.copyStringAttribute(elem, attribute: kAXIdentifierAttribute) ?? ""
        let isComposer = (ident == "ChatBar_ComposerTextView") || role == "AXTextArea" || role == "AXTextField"
        guard isComposer else {
            return (nil, false)
        }
        let val = AccessibilityHelper.copyStringAttribute(elem, attribute: kAXValueAttribute)
        return (val, true)
    }

    /// Reads the current composer text (fast path first, full snapshot fallback) to confirm whether the composer cleared after send.
    public func readCurrentComposerDraft(waPID: pid_t) -> String? {
        let fast = readFocusedComposerFast(waPID: waPID)
        if fast.isComposerFocused {
            return fast.draft
        }
        return captureSnapshot().inputDraftText
    }

    /// Replaces the ENTIRE WhatsApp composer text and verifies AX readback so zero original text remains.
    /// Tier 1: Direct AXUIElementSetAttributeValue(kAXValueAttribute).
    /// Tier 2 (Mac Catalyst UITextView fallback when AXValue is read-only): Focus + Cmd+A + Paste + AX readback verification.
    /// NEVER clicks send or simulates Return. Returns false if readback does not exactly match `text`.
    public func replaceFullComposerText(_ text: String) -> Bool {
        guard AccessibilityHelper.isAccessibilityTrusted(prompt: false),
              let wa = AccessibilityHelper.findRunningWhatsApp() else {
            return false
        }
        let (_, maybeWindow) = AccessibilityHelper.mainWindow(for: wa.processIdentifier)
        guard let window = maybeWindow else { return false }
        let windowFrame = AccessibilityHelper.copyFrame(window) ?? .zero
        let extracted = extractChatComponents(from: window, windowFrame: windowFrame, bundleID: wa.bundleIdentifier, windowTitle: "")
        guard let inputElement = extracted.inputElement else { return false }

        let expected = text.trimmingCharacters(in: .whitespacesAndNewlines)

        // Tier 1: Direct AX write
        if AXUIElementSetAttributeValue(inputElement, kAXValueAttribute as CFString, text as CFTypeRef) == .success {
            let verified = AccessibilityHelper.copyStringAttribute(inputElement, attribute: kAXValueAttribute)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if verified == expected {
                return true
            }
        }

        // Tier 2: Mac Catalyst UITextView fallback (Select-All + Paste + strict AX readback verification)
        _ = AXUIElementSetAttributeValue(inputElement, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        let pb = NSPasteboard.general
        let savedClipboard = pb.string(forType: .string)
        pb.clearContents()
        pb.setString(text, forType: .string)

        Self.postSyntheticCommandKey(virtualKey: 0) // Cmd+A (Select All)
        usleep(35_000)
        Self.postSyntheticCommandKey(virtualKey: 9) // Cmd+V (Paste)
        usleep(90_000)

        let verified = AccessibilityHelper.copyStringAttribute(inputElement, attribute: kAXValueAttribute)?
            .trimmingCharacters(in: .whitespacesAndNewlines)

        // Restore user's previous clipboard content
        pb.clearContents()
        if let prev = savedClipboard {
            pb.setString(prev, forType: .string)
        }

        return verified == expected
    }

    private static func postSyntheticCommandKey(virtualKey: CGKeyCode) {
        let src = CGEventSource(stateID: .hidSystemState)
        if let down = CGEvent(keyboardEventSource: src, virtualKey: virtualKey, keyDown: true) {
            down.flags = .maskCommand
            down.setIntegerValueField(.eventSourceUserData, value: 0x434C4E47)
            down.post(tap: .cgSessionEventTap)
        }
        if let up = CGEvent(keyboardEventSource: src, virtualKey: virtualKey, keyDown: false) {
            up.flags = .maskCommand
            up.setIntegerValueField(.eventSourceUserData, value: 0x434C4E47)
            up.post(tap: .cgSessionEventTap)
        }
    }

    /// Dumps the live WhatsApp Desktop Accessibility tree (role, subrole, description, identifier,
    /// value, parent-child depth, and frame) for real-device diagnostics.
    public func dumpWhatsAppAXTree() -> String {
        let trusted = AccessibilityHelper.isAccessibilityTrusted(prompt: false)
        var lines: [String] = []
        lines.append("=== ChatLingo Live WhatsApp AX Tree Dump ===")
        lines.append("AXIsProcessTrusted: \(trusted)")
        guard let wa = AccessibilityHelper.findRunningWhatsApp() else {
            lines.append("WhatsApp: NOT RUNNING")
            return lines.joined(separator: "\n")
        }
        lines.append("WhatsApp PID: \(wa.processIdentifier), BundleID: \(wa.bundleIdentifier)")
        guard trusted else {
            lines.append("ERROR: Accessibility permission not granted to this process.")
            return lines.joined(separator: "\n")
        }
        let (_, maybeWindow) = AccessibilityHelper.mainWindow(for: wa.processIdentifier)
        guard let window = maybeWindow else {
            lines.append("ERROR: No main window found.")
            return lines.joined(separator: "\n")
        }
        let winFrame = AccessibilityHelper.copyFrame(window) ?? .zero
        lines.append(String(format: "Window Frame: (x=%.1f, y=%.1f, w=%.1f, h=%.1f)", winFrame.origin.x, winFrame.origin.y, winFrame.width, winFrame.height))
        let chatPaneMinX = winFrame.origin.x + winFrame.width * 0.25

        var visited = 0
        let maxNodes = 3000

        func clean(_ s: String?) -> String {
            guard let s = s, !s.isEmpty else { return "" }
            return s.replacingOccurrences(of: "\n", with: "\\n").replacingOccurrences(of: "\r", with: "")
        }

        func visit(_ element: AXUIElement, depth: Int) {
            if visited >= maxNodes || depth > 28 { return }
            visited += 1

            let frame = AccessibilityHelper.copyFrame(element) ?? .zero
            if depth >= 2 && frame.width > 20 && frame.width < winFrame.width * 0.40 && frame.maxX <= chatPaneMinX {
                return
            }

            let role = clean(AccessibilityHelper.copyStringAttribute(element, attribute: kAXRoleAttribute))
            let subrole = clean(AccessibilityHelper.copyStringAttribute(element, attribute: kAXSubroleAttribute))
            let desc = clean(AccessibilityHelper.copyStringAttribute(element, attribute: kAXDescriptionAttribute))
            let ident = clean(AccessibilityHelper.copyStringAttribute(element, attribute: kAXIdentifierAttribute))
            let title = clean(AccessibilityHelper.copyStringAttribute(element, attribute: kAXTitleAttribute))
            let val = clean(AccessibilityHelper.copyStringAttribute(element, attribute: kAXValueAttribute))
            let help = clean(AccessibilityHelper.copyStringAttribute(element, attribute: kAXHelpAttribute))

            let indent = String(repeating: "  ", count: min(depth, 24))
            var parts: [String] = ["\(indent)[\(depth)] role=\(role)"]
            if !subrole.isEmpty { parts.append("subrole=\(subrole)") }
            if !ident.isEmpty { parts.append("id=\(ident)") }
            if !desc.isEmpty { parts.append("desc=\"\(desc)\"") }
            if !title.isEmpty { parts.append("title=\"\(title)\"") }
            if !val.isEmpty { parts.append("val=\"\(val)\"") }
            if !help.isEmpty { parts.append("help=\"\(help)\"") }
            parts.append(String(format: "frame=(%.0f,%.0f,%.0f,%.0f)", frame.origin.x, frame.origin.y, frame.width, frame.height))
            lines.append(parts.joined(separator: " | "))

            for child in AccessibilityHelper.children(of: element) {
                if visited >= maxNodes { break }
                visit(child, depth: depth + 1)
            }
        }

        visit(window, depth: 0)
        lines.append("=== Total visited nodes: \(visited) ===")
        return lines.joined(separator: "\n")
    }

    /// Parsed representation of a single WhatsApp Accessibility message bubble.
    public struct ParsedBubbleMessage: Equatable, Sendable {
        public let text: String
        public let direction: MessageDirection
        public let senderName: String?
        public let timestampLabel: String?
        public let isNonTextSystemOrMedia: Bool

        public init(
            text: String,
            direction: MessageDirection,
            senderName: String? = nil,
            timestampLabel: String? = nil,
            isNonTextSystemOrMedia: Bool = false
        ) {
            self.text = text
            self.direction = direction
            self.senderName = senderName
            self.timestampLabel = timestampLabel
            self.isNonTextSystemOrMedia = isNonTextSystemOrMedia
        }
    }

    /// Strips invisible Unicode bidi/formatting markers that WhatsApp Desktop embeds in AXDescription.
    public static func sanitizeAXString(_ raw: String) -> String {
        let invisibleScalars: Set<Unicode.Scalar> = [
            "\u{200E}", "\u{200F}", "\u{202A}", "\u{202B}", "\u{202C}", "\u{202D}", "\u{202E}",
            "\u{2060}", "\u{2066}", "\u{2067}", "\u{2068}", "\u{2069}", "\u{FEFF}"
        ]
        var result = String.UnicodeScalarView()
        for scalar in raw.unicodeScalars {
            if invisibleScalars.contains(scalar) { continue }
            if scalar == "\u{202F}" || scalar == "\u{00A0}" {
                result.append(" ")
            } else {
                result.append(scalar)
            }
        }
        return String(result).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Parses WhatsApp Desktop Mac Catalyst `WAMessageBubbleTableViewCell` AXDescription metadata.
    /// Supports 1-on-1 chats and group chats in both Chinese and English UI locales.
    /// Relies strictly on verifiable Accessibility sender/routing metadata (never bubble color or screen coordinates).
    public static func parseMessageBubbleDescription(_ rawDescription: String) -> ParsedBubbleMessage? {
        let clean = sanitizeAXString(rawDescription)
        guard !clean.isEmpty else { return nil }

        // Split into comma-separated segments while preserving internal commas in message body
        // Format observed on WhatsApp Desktop 26.x (Mac Catalyst):
        //   Outgoing 1-on-1 : "你的消息, Hello, how are you?, 14:07, 已发送到+ 8 6..., 已读"
        //   Outgoing Group  : "你的消息, Okay, thank you., 年12月10日20:02, 发送到APP testing Team, 已发送"
        //   Incoming 1-on-1 : "消息, Good morning, how are you today?, 14:11, 从+ 8 6...收到"
        //   Incoming Group  : "可能是imin发来的消息, Good understanding..., 11:00, 在Dialog +Cybergate AI agent收到"
        //   English Outgoing: "Your message, Hello, 2:07 PM, Sent to John, Read"
        //   English Incoming: "Message, Good morning, 2:11 PM, Received from John"
        //   English Group   : "Message from Alice, Hi all, 11:00 AM, Received in Team"
        let nonTextPrefixes = [
            "未接视频通话", "未接语音通话", "语音通话", "视频通话", "通话",
            "视频", "照片", "图片", "贴纸", "语音消息", "文档", "文件", "位置", "联系人", "名片",
            "消息和通话已进行端到端加密",
            "missed video call", "missed voice call", "voice call", "video call",
            "video", "photo", "image", "sticker", "voice message", "document", "audio", "location", "contact",
            "messages and calls are end-to-end encrypted"
        ]

        // 1. Inspect leading prefix before first comma
        guard let firstComma = clean.firstIndex(of: ",") else {
            return nil
        }
        let prefixRaw = String(clean[..<firstComma]).trimmingCharacters(in: .whitespacesAndNewlines)
        let prefixLower = prefixRaw.lowercased()

        // 图片可能带有独立的文字说明，保留气泡继续解析；其他媒体和系统消息仍直接跳过。
        let photoSuffixes = ["发来的照片", "发来的图片"]
        let photoSuffix = photoSuffixes.first { prefixRaw.hasSuffix($0) }
        let isPhotoBubble = photoSuffix != nil || ["照片", "图片", "你的照片", "你的图片"].contains(prefixRaw)
            || ["photo", "image", "your photo", "your image"].contains(prefixLower)
            || prefixLower.hasPrefix("photo from ") || prefixLower.hasPrefix("image from ")
        if !isPhotoBubble {
            let nonTextMediaSuffixes = ["发来的视频", "发来的语音消息", "发来的文件", "发来的贴纸", "发来的文档"]
            for suffix in nonTextMediaSuffixes where prefixRaw.hasSuffix(suffix) {
                return ParsedBubbleMessage(text: "", direction: .unknown, isNonTextSystemOrMedia: true)
            }
            for ntp in nonTextPrefixes where prefixLower == ntp || prefixLower.hasPrefix(ntp + " ") {
                return ParsedBubbleMessage(text: "", direction: .unknown, isNonTextSystemOrMedia: true)
            }
        }

        var directionFromPrefix: MessageDirection = .unknown
        var senderName: String? = nil

        if prefixRaw == "你的消息" || prefixLower == "your message" || prefixLower == "you"
            || prefixRaw == "你的照片" || prefixRaw == "你的图片" || prefixLower == "your photo" || prefixLower == "your image" {
            directionFromPrefix = .outgoing
        } else if prefixRaw == "消息" || prefixLower == "message" {
            directionFromPrefix = .incoming
        } else if let suffix = photoSuffix {
            directionFromPrefix = .incoming
            var sender = String(prefixRaw.dropLast(suffix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            if sender.hasPrefix("可能是") {
                sender = String(sender.dropFirst("可能是".count)).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if !sender.isEmpty { senderName = sender }
        } else if prefixLower.hasPrefix("photo from ") || prefixLower.hasPrefix("image from ") {
            directionFromPrefix = .incoming
            let sender = String(prefixRaw.dropFirst("photo from ".count)).trimmingCharacters(in: .whitespacesAndNewlines)
            if !sender.isEmpty { senderName = sender }
        } else if prefixRaw.hasSuffix("发来的消息") {
            directionFromPrefix = .incoming
            var sender = String(prefixRaw.dropLast("发来的消息".count)).trimmingCharacters(in: .whitespacesAndNewlines)
            if sender.hasPrefix("可能是") {
                sender = String(sender.dropFirst("可能是".count)).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if !sender.isEmpty { senderName = sender }
        } else if prefixLower.hasPrefix("message from ") {
            directionFromPrefix = .incoming
            let sender = String(prefixRaw.dropFirst("message from ".count)).trimmingCharacters(in: .whitespacesAndNewlines)
            if !sender.isEmpty { senderName = sender }
        } else if prefixLower.hasSuffix(" sent a message") {
            directionFromPrefix = .incoming
            let sender = String(prefixRaw.dropLast(" sent a message".count)).trimmingCharacters(in: .whitespacesAndNewlines)
            if !sender.isEmpty { senderName = sender }
        }

        // 2. Strip trailing delivery status, quoted-message metadata, & routing metadata from the remainder
        var body = String(clean[clean.index(after: firstComma)...]).trimmingCharacters(in: .whitespacesAndNewlines)

        // Strip trailing quoted-reply clause that WhatsApp appends AFTER routing metadata in Mac Catalyst AXDescription:
        // Delimiter before "引用消息" may be ",", "，", "。", ".", newline, or space:
        // e.g. "picture not clear, 09:56, 在APP testing Team收到。引用消息, 0741263415..."
        if let quoteRegex = try? NSRegularExpression(
            pattern: #"[\s,，。.]+(引用消息|引用的消息|quoted message|replying to)\b.*$"#,
            options: [.caseInsensitive, .dotMatchesLineSeparators]
        ) {
            let fullRange = NSRange(body.startIndex..., in: body)
            body = quoteRegex.stringByReplacingMatches(in: body, options: [], range: fullRange, withTemplate: "")
                .trimmingCharacters(in: CharacterSet(charactersIn: " \t\n\r。.,，"))
        }

        // Handle leading quoted-reply prefix if present before actual body
        if let replyComma = body.firstIndex(of: ",") {
            let maybeReplyHeader = String(body[..<replyComma]).trimmingCharacters(in: .whitespacesAndNewlines)
            let lowerReply = maybeReplyHeader.lowercased()
            if maybeReplyHeader.hasPrefix("回复了") || maybeReplyHeader.hasPrefix("回复") || lowerReply.hasPrefix("replied to ") || lowerReply.hasPrefix("replying to ") {
                let afterReply = String(body[body.index(after: replyComma)...]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !afterReply.isEmpty {
                    body = afterReply
                }
            }
        }

        var directionFromSuffix: MessageDirection = .unknown

        let trailingStatusTokens = ["已读", "已送达", "已发送", "正在发送", "已编辑", "read", "delivered", "sent", "sending", "edited"]
        // Repeatedly strip known trailing status tokens
        while let lastComma = body.lastIndex(of: ",") {
            let tail = String(body[body.index(after: lastComma)...]).trimmingCharacters(in: CharacterSet(charactersIn: " \t\n\r。."))
            if trailingStatusTokens.contains(tail.lowercased()) {
                if ["已读", "已送达", "已发送", "正在发送", "read", "delivered", "sent", "sending"].contains(tail.lowercased()) {
                    if directionFromSuffix == .unknown { directionFromSuffix = .outgoing }
                }
                body = String(body[..<lastComma]).trimmingCharacters(in: .whitespacesAndNewlines)
            } else {
                break
            }
        }

        // Strip routing clause (note: phone numbers inside "从+ 8 6,1 7 7,6 6 5 5,0 5 0 7收到" contain commas!)
        // So match the last occurrence of known routing markers directly
        let outgoingRoutingMarkers = [", 已发送到", ",已发送到", ", 发送到", ",发送到", ", Sent to ", ", sent to "]
        let incomingRoutingMarkers = [", 从", ",从", ", 在", ",在", ", Received from ", ", received from ", ", Received in ", ", received in "]

        var matchedRouting = false
        for marker in outgoingRoutingMarkers {
            if let range = body.range(of: marker, options: .backwards) {
                directionFromSuffix = .outgoing
                body = String(body[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
                matchedRouting = true
                break
            }
        }
        if !matchedRouting {
            for marker in incomingRoutingMarkers {
                if let range = body.range(of: marker, options: .backwards) {
                    let afterMarker = String(body[range.upperBound...]).trimmingCharacters(in: CharacterSet(charactersIn: " \t\n\r。."))
                    // Verify incoming routing ends with "收到" for Chinese markers (", 从" / ", 在")
                    let isZhMarker = marker.contains("从") || marker.contains("在")
                    if !isZhMarker || afterMarker.hasSuffix("收到") {
                        directionFromSuffix = .incoming
                        body = String(body[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
                        matchedRouting = true
                        break
                    }
                }
            }
        }

        // Strip trailing "已编辑"/"edited" or pure numeric reaction/index token right after timestamp if present
        while let lastComma = body.lastIndex(of: ",") {
            let tail = String(body[body.index(after: lastComma)...]).trimmingCharacters(in: .whitespacesAndNewlines)
            let tailLower = tail.lowercased()
            if tailLower == "已编辑" || tailLower == "edited" {
                body = String(body[..<lastComma]).trimmingCharacters(in: .whitespacesAndNewlines)
            } else {
                break
            }
        }

        // 3. Strip trailing timestamp segment (e.g. "14:11", "2:11 PM", "年10月14日20:17", "昨天 14:11")
        var timestampLabel: String? = nil
        if let lastComma = body.lastIndex(of: ",") {
            let candidateTs = String(body[body.index(after: lastComma)...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if isBubbleTimestampSegment(candidateTs) {
                timestampLabel = candidateTs
                body = String(body[..<lastComma]).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }

        let finalText = body.trimmingCharacters(in: .whitespacesAndNewlines)
        // 无说明的图片在移除路由信息后只剩时间，不应将时间当作消息翻译。
        if isPhotoBubble && (finalText.isEmpty || isBubbleTimestampSegment(finalText)) {
            return ParsedBubbleMessage(text: "", direction: .unknown, isNonTextSystemOrMedia: true)
        }
        guard !finalText.isEmpty else { return nil }

        // Combine verifiable prefix + suffix direction signals (never contradict; prefer explicit agreement)
        let finalDirection: MessageDirection
        if directionFromPrefix != .unknown && directionFromSuffix != .unknown {
            finalDirection = (directionFromPrefix == directionFromSuffix) ? directionFromPrefix : .unknown
        } else if directionFromPrefix != .unknown {
            finalDirection = directionFromPrefix
        } else {
            finalDirection = directionFromSuffix
        }

        return ParsedBubbleMessage(
            text: finalText,
            direction: finalDirection,
            senderName: senderName,
            timestampLabel: timestampLabel,
            isNonTextSystemOrMedia: false
        )
    }

    private static func isBubbleTimestampSegment(_ segment: String) -> Bool {
        let s = segment.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty && s.count <= 32 else { return false }
        let patterns = [
            #"^\d{1,2}:\d{2}(\s?[APap][Mm])?$"#,
            #"^年?\d{1,2}月\d{1,2}日\s?\d{1,2}:\d{2}$"#,
            #"^\d{4}年\d{1,2}月\d{1,2}日\s?\d{1,2}:\d{2}$"#,
            #"^(昨天|今天|前天|Yesterday|Today)\s*\d{1,2}:\d{2}(\s?[APap][Mm])?$"#
        ]
        return patterns.contains { s.range(of: $0, options: .regularExpression) != nil }
    }

    // MARK: - Private AX Extraction

    private struct ExtractedChat {
        var conversationID: String?
        var contactName: String?
        var messages: [WhatsAppMessage]
        var directionReliable: Bool
        var inputElement: AXUIElement?
        var inputDraftText: String?
        var selectedText: String?
        var composerFrame: CGRect
        var sendButtonFrame: CGRect
        var messagesViewportFrame: CGRect
        var note: String
        var messageBubbleFrames: [CGRect]
    }

    private func extractChatComponents(
        from window: AXUIElement,
        windowFrame: CGRect,
        bundleID: String,
        windowTitle: String
    ) -> ExtractedChat {
        var composerByIdentifier: (element: AXUIElement, frame: CGRect, draft: String?, selected: String?)? = nil
        var fallbackInputCandidates: [(element: AXUIElement, frame: CGRect, draft: String?, selected: String?)] = []
        var sendButtonFrame: CGRect = .zero
        var headerContactName: String? = nil
        var tableContactName: String? = nil
        var tableRawDescription: String = ""
        var messagesTableRawFrame: CGRect = .zero
        var activeHeaderBottomY: CGFloat = windowFrame.origin.y + 44.0
        var bubbleMessages: [(parsed: ParsedBubbleMessage, frame: CGRect, rawDesc: String)] = []
        var messageBubbleFrames: [CGRect] = []
        var fallbackRightPaneCandidates: [(text: String, frame: CGRect, description: String, identifier: String, help: String)] = []

        var foundMessagesTable = false
        var skippedNonTextBubbles = 0
        var visitedCount = 0
        var prunedSidebarNodes = 0
        let maxNodes = 2500

        let chatPaneMinX = windowFrame.origin.x + windowFrame.width * 0.30
        let headerMaxY = windowFrame.origin.y + 125.0

        func visit(_ element: AXUIElement, depth: Int, insideMessagesTable: Bool) {
            if visitedCount >= maxNodes || depth > 26 { return }
            visitedCount += 1

            let role = AccessibilityHelper.copyStringAttribute(element, attribute: kAXRoleAttribute) ?? ""
            let identifier = AccessibilityHelper.copyStringAttribute(element, attribute: kAXIdentifierAttribute) ?? ""

            // Explicitly prune WhatsApp left chat-list sidebar by AXIdentifier so preview rows never leak into active chat
            if identifier == "ChatListView_TableView" || identifier == "ChatListView_chipButtonsCell" {
                prunedSidebarNodes += 1
                return
            }

            let frame = AccessibilityHelper.copyFrame(element) ?? .zero
            let desc = AccessibilityHelper.copyStringAttribute(element, attribute: kAXDescriptionAttribute) ?? ""
            let title = AccessibilityHelper.copyStringAttribute(element, attribute: kAXTitleAttribute) ?? ""
            let value = AccessibilityHelper.copyStringAttribute(element, attribute: kAXValueAttribute) ?? ""
            let help = AccessibilityHelper.copyStringAttribute(element, attribute: kAXHelpAttribute) ?? ""

            // Active chat header contact / group name
            if identifier == "NavigationBar_HeaderViewButton" {
                let cleanHeader = Self.sanitizeAXString(desc.isEmpty ? title : desc)
                if !cleanHeader.isEmpty {
                    headerContactName = cleanHeader
                }
                if frame.maxY > activeHeaderBottomY {
                    activeHeaderBottomY = frame.maxY + 4.0
                }
            }

            // Active chat message list container
            let isMessagesTable = insideMessagesTable || identifier == "ChatMessagesTableView"
            if identifier == "ChatMessagesTableView" {
                foundMessagesTable = true
                if frame.width > 0 && frame.height > 0 {
                    messagesTableRawFrame = frame
                }
                let cleanTableDesc = Self.sanitizeAXString(desc)
                tableRawDescription = cleanTableDesc
                if cleanTableDesc.hasPrefix("与") && cleanTableDesc.hasSuffix("的聊天消息") {
                    let extracted = String(cleanTableDesc.dropFirst(1).dropLast("的聊天消息".count))
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if !extracted.isEmpty { tableContactName = extracted }
                } else if cleanTableDesc.lowercased().hasPrefix("messages with ") {
                    let extracted = String(cleanTableDesc.dropFirst("messages with ".count))
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if !extracted.isEmpty { tableContactName = extracted }
                }
            }

            // Composer input box & Send button
            if identifier == "ChatBar_ComposerTextView" {
                let selected = AccessibilityHelper.copyStringAttribute(element, attribute: kAXSelectedTextAttribute)
                composerByIdentifier = (element, frame, value.isEmpty ? nil : value, (selected?.isEmpty ?? true) ? nil : selected)
            } else if identifier == "ChatBar_SendButton" || (role == "AXButton" && (Self.sanitizeAXString(desc) == "发送" || Self.sanitizeAXString(desc).lowercased() == "send") && frame.origin.y > windowFrame.maxY - 90) {
                sendButtonFrame = frame
            } else if role == "AXTextArea" || role == "AXTextField" {
                let selected = AccessibilityHelper.copyStringAttribute(element, attribute: kAXSelectedTextAttribute)
                fallbackInputCandidates.append((element, frame, value.isEmpty ? nil : value, (selected?.isEmpty ?? true) ? nil : selected))
            }

            // Structured WhatsApp message bubble inside ChatMessagesTableView
            if isMessagesTable && identifier == "WAMessageBubbleTableViewCell" && role == "AXStaticText" {
                // 不可翻译的图片等气泡也占据显示空间，避免前一条译文遮住它们。
                if frame.width > 0 && frame.height > 0 { messageBubbleFrames.append(frame) }
                if let parsed = Self.parseMessageBubbleDescription(desc) {
                    if parsed.isNonTextSystemOrMedia {
                        skippedNonTextBubbles += 1
                    } else {
                        bubbleMessages.append((parsed, frame, desc))
                    }
                }
            } else if isMessagesTable && !foundMessagesTable {
                // Unreachable branch kept clean
            } else if !isMessagesTable && !foundMessagesTable {
                // Fallback only if ChatMessagesTableView doesn't exist in another WhatsApp build
                let inRightPane = frame != .zero && frame.origin.x >= chatPaneMinX
                if inRightPane && frame.origin.y > headerMaxY && frame.origin.y < windowFrame.maxY - 56 {
                    let rawText = pickBestReadableText(value: value, title: title, description: desc)
                    if !rawText.isEmpty && role == "AXStaticText" && !isLikelyTimestampOrMeta(rawText) {
                        fallbackRightPaneCandidates.append((rawText, frame, desc, identifier, help))
                    }
                }
            }

            for child in AccessibilityHelper.children(of: element) {
                if visitedCount >= maxNodes { break }
                visit(child, depth: depth + 1, insideMessagesTable: isMessagesTable)
            }
        }

        visit(window, depth: 0, insideMessagesTable: false)

        let normalizedHeaderName = headerContactName?
            .components(separatedBy: CharacterSet(charactersIn: "\n,，"))
            .first?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let contactName = tableContactName ?? ((normalizedHeaderName?.isEmpty == false) ? normalizedHeaderName : headerContactName)
        // Stable conversationID: prefer WhatsApp's canonical ChatMessagesTableView AXDescription
        // (which NEVER fluctuates with online/last-seen/typing status in 1-on-1 private chats).
        let conversationID: String?
        if !tableRawDescription.isEmpty {
            let convKey = "wa:\(bundleID)|table:\(tableRawDescription)"
            conversationID = String(WhatsAppMessage.sha256Hex(convKey).prefix(20))
        } else if let stableName = contactName, !stableName.isEmpty {
            let convKey = "wa:\(bundleID)|contact:\(stableName)"
            conversationID = String(WhatsAppMessage.sha256Hex(convKey).prefix(20))
        } else {
            conversationID = nil
        }

        let composer = composerByIdentifier ?? fallbackInputCandidates
            .filter { $0.frame.origin.x >= chatPaneMinX - 20 || fallbackInputCandidates.count == 1 }
            .max(by: { $0.frame.origin.y < $1.frame.origin.y })
            .map { ($0.element, $0.frame, $0.draft, $0.selected) }

        // Compute visible message viewport strictly between active header bottom and composer top
        let rawViewport = (messagesTableRawFrame.width > 0 && messagesTableRawFrame.height > 0)
            ? messagesTableRawFrame
            : CGRect(
                x: chatPaneMinX,
                y: activeHeaderBottomY,
                width: max(windowFrame.maxX - chatPaneMinX, 0),
                height: max(windowFrame.maxY - activeHeaderBottomY - 56.0, 0)
            )
        let viewportTop = max(rawViewport.minY, activeHeaderBottomY)
        let composerTop = (composer?.frame.minY ?? 0) > viewportTop ? (composer!.frame.minY - 8.0) : (rawViewport.maxY - 56.0)
        let viewportBottom = min(rawViewport.maxY, composerTop)
        let messagesViewportFrame = CGRect(
            x: rawViewport.minX,
            y: viewportTop,
            width: rawViewport.width,
            height: max(viewportBottom - viewportTop, 0)
        )

        var resolvedDirectionCount = 0
        var unknownCount = 0
        var messages: [WhatsAppMessage] = []
        var occurrenceCounter: [String: Int] = [:]

        if foundMessagesTable {
            let sortedBubbles = bubbleMessages.sorted(by: { $0.frame.origin.y < $1.frame.origin.y })
            for item in sortedBubbles {
                if item.parsed.direction == .unknown {
                    unknownCount += 1
                } else {
                    resolvedDirectionCount += 1
                }
                let occKey = "\(item.parsed.direction.rawValue)|\(item.parsed.senderName ?? "")|\(item.parsed.timestampLabel ?? "")|\(item.parsed.text)"
                let occIndex = occurrenceCounter[occKey] ?? 0
                occurrenceCounter[occKey] = occIndex + 1

                messages.append(WhatsAppMessage(
                    conversationID: conversationID ?? (contactName ?? "unknown"),
                    contactName: contactName ?? "当前聊天",
                    text: item.parsed.text,
                    direction: item.parsed.direction,
                    senderName: item.parsed.senderName,
                    timestampLabel: item.parsed.timestampLabel,
                    occurrenceIndex: occIndex,
                    axFrame: item.frame
                ))
            }
        } else {
            var seenKey = Set<String>()
            let uniqueFallback = fallbackRightPaneCandidates
                .sorted(by: { $0.frame.origin.y < $1.frame.origin.y })
                .filter { item in
                    let yBucket = Int(item.frame.origin.y / 16.0)
                    return seenKey.insert("\(yBucket)|\(item.text)").inserted
                }
            let paneLeft = chatPaneMinX
            let paneWidth = max(windowFrame.width - (chatPaneMinX - windowFrame.origin.x), 200)
            let paneMidX = paneLeft + paneWidth * 0.52

            for item in uniqueFallback {
                let direction = Self.classifyDirection(
                    frame: item.frame,
                    description: item.description,
                    identifier: item.identifier,
                    help: item.help,
                    paneLeft: paneLeft,
                    paneMidX: paneMidX,
                    paneRight: windowFrame.maxX
                )
                if direction == .unknown {
                    unknownCount += 1
                } else {
                    resolvedDirectionCount += 1
                }
                let occKey = "\(direction.rawValue)|\(item.text)"
                let occIndex = occurrenceCounter[occKey] ?? 0
                occurrenceCounter[occKey] = occIndex + 1

                messages.append(WhatsAppMessage(
                    conversationID: conversationID ?? (contactName ?? "unknown"),
                    contactName: contactName ?? "当前聊天",
                    text: item.text,
                    direction: direction,
                    occurrenceIndex: occIndex,
                    axFrame: item.frame
                ))
            }
        }

        // Resilient direction reliability:
        // If some individual messages are .unknown, keep them for diagnostics and DO NOT disable
        // auto-translation for the entire chat as long as verifiable direction messages exist.
        let directionReliable = resolvedDirectionCount > 0
        let note: String
        if contactName == nil && messages.isEmpty {
            note = "未检测到活跃聊天（已扫描 \(visitedCount) 节点，跳过侧边栏 \(prunedSidebarNodes) 分支；请确认 WhatsApp 已打开具体会话窗口）"
        } else if messages.isEmpty {
            note = "活跃聊天「\(contactName ?? "")」暂无可翻译文本消息（跳过非文本/系统气泡 \(skippedNonTextBubbles) 条）"
        } else if !directionReliable {
            note = "已检测到 \(messages.count) 条消息，但均缺少可验证收发方向标识（已暂停自动翻译；已扫描 \(visitedCount) 节点）"
        } else if unknownCount > 0 {
            note = "活跃聊天「\(contactName ?? "当前聊天")」：已可靠识别 \(resolvedDirectionCount) 条消息方向（另有 \(unknownCount) 条方向未知已跳过，不影响自动翻译）"
        } else {
            note = "活跃聊天「\(contactName ?? "当前聊天")」：已可靠识别 \(resolvedDirectionCount) 条消息方向"
        }

        return ExtractedChat(
            conversationID: conversationID,
            contactName: contactName,
            messages: messages,
            directionReliable: directionReliable,
            inputElement: composer?.element,
            inputDraftText: composer?.draft,
            selectedText: composer?.selected,
            composerFrame: composer?.frame ?? .zero,
            sendButtonFrame: sendButtonFrame,
            messagesViewportFrame: messagesViewportFrame,
            note: note,
            messageBubbleFrames: messageBubbleFrames
        )
    }

    /// Classifies message direction strictly from verified AX metadata or unambiguous horizontal layout.
    /// NEVER guesses from bubble colors or unverified heuristics.
    public static func classifyDirection(
        frame: CGRect,
        description: String,
        identifier: String,
        help: String = "",
        paneLeft: CGFloat,
        paneMidX: CGFloat,
        paneRight: CGFloat
    ) -> MessageDirection {
        let meta = (description + " " + identifier + " " + help).lowercased()

        // Explicit outgoing cues in WhatsApp accessibility descriptions/identifiers
        let outgoingCues = [
            "outgoing", "your message", "you:", "sent", "delivered", "read",
            "你的消息", "你:", "已发送", "已送达", "已读"
        ]
        for cue in outgoingCues where meta.contains(cue) {
            return .outgoing
        }

        // Explicit incoming cues in WhatsApp accessibility descriptions/identifiers
        let incomingCues = [
            "incoming", "received", "message from", "来自"
        ]
        for cue in incomingCues where meta.contains(cue) {
            return .incoming
        }

        // Strict non-overlapping geometric fallback ONLY when pane width and bubble bounds are unambiguous
        guard frame.width > 0 && paneRight > paneLeft + 260 else {
            return .unknown
        }
        let distFromLeft = frame.minX - paneLeft
        let distFromRight = paneRight - frame.maxX
        if distFromLeft >= 0 && distFromLeft < 110 && distFromRight > distFromLeft + 80 && frame.midX < paneMidX {
            return .incoming
        }
        if distFromRight >= 0 && distFromRight < 110 && distFromLeft > distFromRight + 80 && frame.midX > paneMidX {
            return .outgoing
        }
        return .unknown
    }

    private func pickBestReadableText(value: String, title: String, description: String) -> String {
        let v = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if !v.isEmpty { return v }
        let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !t.isEmpty { return t }
        return ""
    }

    private func isLikelyHeaderActionButton(_ text: String) -> Bool {
        let lower = text.lowercased()
        let ignored = ["search", "call", "video", "voice", "more", "menu", "搜索", "通话", "视频", "更多"]
        return ignored.contains(lower)
    }

    private func isLikelyTimestampOrMeta(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.count <= 1 { return true }
        // Match short timestamps like 10:23, 09:45 AM, 22:10
        let pattern = #"^\d{1,2}:\d{2}(\s?[APap][Mm])?$"#
        if trimmed.range(of: pattern, options: .regularExpression) != nil {
            return true
        }
        return false
    }
}
