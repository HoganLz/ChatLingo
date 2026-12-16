import Foundation
import AppKit
import SwiftUI
import CryptoKit
import os
import ChatLingoShared

/// Screen resolution metadata for multi-display coordinate conversion.
public struct ResolvedDisplayInfo: Equatable, Sendable {
    public let screenID: UInt32
    public let visibleFrame: CGRect
    public let primaryScreenHeight: CGFloat

    public init(screenID: UInt32, visibleFrame: CGRect, primaryScreenHeight: CGFloat) {
        self.screenID = screenID
        self.visibleFrame = visibleFrame
        self.primaryScreenHeight = primaryScreenHeight
    }
}

/// Computed placement for one translation card inside the unified viewport overlay.
public struct InlineCardPlacement: Equatable, Sendable {
    /// Card frame in local coordinates relative to `messagesViewportFrame` (top-left origin).
    public let localRect: CGRect
    /// Card frame in global Quartz/AX coordinates.
    public let globalAXRect: CGRect
    /// True when vertical gap to the next bubble is tight and compact single-line styling is used.
    public let isCompact: Bool

    public init(localRect: CGRect, globalAXRect: CGRect, isCompact: Bool) {
        self.localRect = localRect
        self.globalAXRect = globalAXRect
        self.isCompact = isCompact
    }
}

/// Pure, unit-testable multi-screen coordinate conversion and per-bubble layout engine.
/// Places each translation card directly underneath (or tightly adjacent when gap < 22pt) its own message bubble,
/// matching left/right alignment and NEVER degrading into a separate right-side vertical column.
public enum InlineCardGeometry {
    /// Returns the primary display height (the screen whose AppKit origin is `(0, 0)`),
    /// which macOS Quartz/Accessibility uses as the global Y-inversion reference across ALL monitors.
    public static func primaryScreenHeight(screens: [(origin: CGPoint, height: CGFloat)]) -> CGFloat {
        if let primary = screens.first(where: { abs($0.origin.x) < 0.5 && abs($0.origin.y) < 0.5 }) {
            return primary.height
        }
        return screens.first?.height ?? 900.0
    }

    /// Converts a Quartz/Accessibility rect (top-left origin on primary display) into AppKit NSScreen coordinates (bottom-left origin).
    public static func convertAXRectToAppKit(_ axRect: CGRect, primaryScreenHeight: CGFloat) -> NSRect {
        let appKitY = primaryScreenHeight - (axRect.origin.y + axRect.height)
        return NSRect(x: axRect.origin.x, y: appKitY, width: axRect.width, height: axRect.height)
    }

    /// Resolves the target NSScreen (and its CGDirectDisplayID) that contains the given AX rect.
    @MainActor
    public static func resolveDisplayAndClamp(axRect: CGRect) -> (appKitFrame: NSRect, display: ResolvedDisplayInfo) {
        let screens = NSScreen.screens
        let screenMetrics = screens.map { (origin: $0.frame.origin, height: $0.frame.height) }
        let primaryH = primaryScreenHeight(screens: screenMetrics)
        let appKitFrame = convertAXRectToAppKit(axRect, primaryScreenHeight: primaryH)

        let center = CGPoint(x: appKitFrame.midX, y: appKitFrame.midY)
        let targetScreen = screens.first(where: { $0.frame.contains(center) })
            ?? screens.first(where: { $0.frame.intersects(appKitFrame) })
            ?? screens.first(where: { abs($0.frame.origin.x) < 0.5 && abs($0.frame.origin.y) < 0.5 })
            ?? NSScreen.main

        let screenID: UInt32
        let visibleFrame: CGRect
        if let screen = targetScreen {
            let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
            screenID = num?.uint32Value ?? 0
            visibleFrame = screen.visibleFrame
        } else {
            screenID = 0
            visibleFrame = CGRect(x: 0, y: 0, width: 1440, height: 900)
        }

        return (appKitFrame, ResolvedDisplayInfo(screenID: screenID, visibleFrame: visibleFrame, primaryScreenHeight: primaryH))
    }

    /// Computes a single message's translation card placement inside `viewportAXFrame`.
    /// - Returns `nil` when the original message bubble has scrolled outside `viewportAXFrame`.
    /// - Incoming messages align to `bubble.minX` (left-aligned); Outgoing messages align to `bubble.maxX` (right-aligned).
    /// - Never overlaps other original message bubbles or the bottom composer.
    /// - Never degrades into a separate right-side sidebar column.
    public static func computeUnifiedCardPlacement(
        bubbleAXFrame: CGRect,
        direction: MessageDirection,
        preferredCardHeight: CGFloat,
        viewportAXFrame: CGRect,
        otherBubbleFrames: [CGRect],
        alreadyPlacedGlobalCards: [CGRect] = [],
        verticalGap: CGFloat = 2.0
    ) -> InlineCardPlacement? {
        guard bubbleAXFrame.width > 4, bubbleAXFrame.height > 4,
              viewportAXFrame.width > 120, viewportAXFrame.height > 40 else {
            return nil
        }

        // Original bubble must be visible inside the active chat viewport
        let intersection = bubbleAXFrame.intersection(viewportAXFrame)
        guard !intersection.isNull && intersection.height >= min(bubbleAXFrame.height * 0.45, 16.0) else {
            return nil
        }

        let maxAllowedWidth = max(160.0, min(420.0, viewportAXFrame.width - 28.0))
        let matchedWidth = min(max(bubbleAXFrame.width, 168.0), maxAllowedWidth)
        // P2: Compact card height strictly controlled to 32..48pt (1 line preferred, max 2 lines; hover shows full text)
        let cardHeight = max(32.0, min(preferredCardHeight, 48.0))

        // Horizontal alignment strictly matching original message direction
        let rawX = (direction == .outgoing) ? (bubbleAXFrame.maxX - matchedWidth) : bubbleAXFrame.minX
        let cardX = min(max(viewportAXFrame.minX + 6.0, rawX), viewportAXFrame.maxX - 6.0 - matchedWidth)
        let allObstacles = otherBubbleFrames + alreadyPlacedGlobalCards

        // Check clear vertical space beneath this bubble in its own column
        let nextBubbleTop = otherBubbleFrames
            .filter { other in
                other.minY >= bubbleAXFrame.maxY - 2.0
                    && other.maxX > cardX + 4.0
                    && other.minX < cardX + matchedWidth - 4.0
            }
            .map(\.minY)
            .min() ?? viewportAXFrame.maxY
        let spaceBelow = min(nextBubbleTop, viewportAXFrame.maxY) - (bubbleAXFrame.maxY + verticalGap)

        // 1. Primary: Directly beneath the original message (ZERO overlap with original or adjacent bubbles)
        let preferredBelowY = bubbleAXFrame.maxY + verticalGap
        if spaceBelow >= cardHeight {
            let belowRect = CGRect(x: cardX, y: preferredBelowY, width: matchedWidth, height: cardHeight)
            let overlaps = allObstacles.contains { $0.intersects(belowRect.insetBy(dx: 1.0, dy: 1.0)) }
            if !overlaps {
                return makePlacement(globalRect: belowRect, viewport: viewportAXFrame, isCompact: cardHeight <= 36.0)
            }
        }

        // 2. Single-line compact card (32pt) directly beneath the original message when gap is 32..48pt
        if spaceBelow >= 32.0 {
            let fittedH = min(spaceBelow - 1.0, cardHeight)
            let fittedRect = CGRect(x: cardX, y: preferredBelowY, width: matchedWidth, height: fittedH)
            let overlaps = allObstacles.contains { $0.intersects(fittedRect.insetBy(dx: 1.0, dy: 1.0)) }
            if !overlaps {
                return makePlacement(globalRect: fittedRect, viewport: viewportAXFrame, isCompact: true)
            }
        }

        // 3. Bottom-pinned bubble (e.g. latest message flush above composer): place cleanly directly ABOVE in same column
        let prevObstacleBottom = allObstacles
            .filter { obs in
                obs.maxY <= bubbleAXFrame.minY + 2.0
                    && obs.maxX > cardX + 4.0
                    && obs.minX < cardX + matchedWidth - 4.0
            }
            .map(\.maxY)
            .max() ?? viewportAXFrame.minY
        let spaceAbove = (bubbleAXFrame.minY - verticalGap) - max(prevObstacleBottom, viewportAXFrame.minY)
        if preferredBelowY + 32.0 > viewportAXFrame.maxY - 2.0 && spaceAbove >= 32.0 {
            let aboveH = min(spaceAbove - 1.0, cardHeight)
            let aboveRect = CGRect(x: cardX, y: bubbleAXFrame.minY - verticalGap - aboveH, width: matchedWidth, height: aboveH)
            let overlapsAbove = allObstacles.contains { $0.intersects(aboveRect.insetBy(dx: 1.0, dy: 1.0)) }
            if !overlapsAbove {
                return makePlacement(globalRect: aboveRect, viewport: viewportAXFrame, isCompact: aboveH <= 36.0)
            }
        }

        // 4. Tightly stacked consecutive bubbles (e.g. 5pt vertical gap):
        //    To avoid covering either the original bubble OR the next adjacent message, tuck a 32pt compact strip
        //    into the clear horizontal space on the exact same row, strictly clamped against all obstacles.
        let sideH: CGFloat = min(cardHeight, max(32.0, min(bubbleAXFrame.height, 40.0)))
        let sideY = min(max(viewportAXFrame.minY + 2.0, bubbleAXFrame.minY), viewportAXFrame.maxY - sideH - 2.0)

        if direction == .outgoing {
            let rightEdge = bubbleAXFrame.minX - 6.0
            let blockingMaxX = allObstacles
                .filter { $0.maxY > sideY + 1.0 && $0.minY < sideY + sideH - 1.0 && $0.minX < rightEdge }
                .map(\.maxX)
                .max() ?? (viewportAXFrame.minX + 6.0)
            let clearLeftEdge = max(viewportAXFrame.minX + 6.0, blockingMaxX + 6.0)
            let clearWidth = rightEdge - clearLeftEdge
            if clearWidth >= 110.0 {
                let chipW = min(matchedWidth, clearWidth)
                let rowRect = CGRect(x: rightEdge - chipW, y: sideY, width: chipW, height: sideH)
                if !allObstacles.contains(where: { $0.intersects(rowRect.insetBy(dx: 1.0, dy: 1.0)) }) {
                    return makePlacement(globalRect: rowRect, viewport: viewportAXFrame, isCompact: true)
                }
            }
        } else {
            let leftEdge = bubbleAXFrame.maxX + 6.0
            let blockingMinX = allObstacles
                .filter { $0.maxY > sideY + 1.0 && $0.minY < sideY + sideH - 1.0 && $0.maxX > leftEdge }
                .map(\.minX)
                .min() ?? (viewportAXFrame.maxX - 6.0)
            let clearRightEdge = min(viewportAXFrame.maxX - 6.0, blockingMinX - 6.0)
            let clearWidth = clearRightEdge - leftEdge
            if clearWidth >= 110.0 {
                let chipW = min(matchedWidth, clearWidth)
                let rowRect = CGRect(x: leftEdge, y: sideY, width: chipW, height: sideH)
                if !allObstacles.contains(where: { $0.intersects(rowRect.insetBy(dx: 1.0, dy: 1.0)) }) {
                    return makePlacement(globalRect: rowRect, viewport: viewportAXFrame, isCompact: true)
                }
            }
        }

        return nil
    }

    private static func makePlacement(globalRect: CGRect, viewport: CGRect, isCompact: Bool) -> InlineCardPlacement {
        let localRect = CGRect(
            x: globalRect.origin.x - viewport.origin.x,
            y: globalRect.origin.y - viewport.origin.y,
            width: globalRect.width,
            height: globalRect.height
        )
        return InlineCardPlacement(localRect: localRect, globalAXRect: globalRect, isCompact: isCompact)
    }
}

/// Translation record strictly bound 1-to-1 to a WhatsApp message within a specific conversation.
/// Wraps the single authoritative `TranslationRecord` so Preview, Hover, and Copy ALWAYS read `record.fullTranslation`.
public struct InlineTranslationEntry: Identifiable, Equatable, Sendable {
    public var id: String { messageID }
    public let record: TranslationRecord
    public var conversationID: String { record.conversationID }
    public var messageID: String { record.messageID }
    public var originalTextHash: String { record.sourceTextHash }
    public var translationID: UUID { record.translationID }
    public var translationText: String { record.fullTranslation }
    public var fullTranslationHash: String { record.fullTranslationHash }
    public let contactName: String
    public let direction: MessageDirection
    public let sourceText: String
    public let sourceLanguage: LanguageCode
    public var targetLanguage: LanguageCode { record.targetLanguage }
    public let providerName: String
    public let badgeLabel: String?
    public var axFrame: CGRect

    public init(
        conversationID: String = "",
        messageID: String,
        translationID: UUID = UUID(),
        contactName: String,
        direction: MessageDirection,
        sourceText: String,
        translationText: String,
        sourceLanguage: LanguageCode,
        targetLanguage: LanguageCode,
        providerID: String = "",
        providerName: String,
        modelID: String = "",
        cacheHit: Bool = false,
        apiRequestCount: Int = 0,
        badgeLabel: String? = nil,
        axFrame: CGRect = .zero
    ) {
        let effectiveConvID = conversationID.isEmpty ? contactName : conversationID
        let srcHash = Self.sha256Hex(sourceText.trimmingCharacters(in: .whitespacesAndNewlines))
        self.record = TranslationRecord(
            conversationID: effectiveConvID,
            messageID: messageID,
            sourceTextHash: srcHash,
            targetLanguage: targetLanguage,
            translationID: translationID,
            fullTranslation: translationText,
            provider: providerID.isEmpty ? providerName : providerID,
            modelID: modelID.isEmpty ? (providerID.isEmpty ? providerName : providerID) : modelID,
            status: .completed,
            cacheHit: cacheHit,
            apiRequestCount: apiRequestCount
        )
        self.contactName = contactName
        self.direction = direction
        self.sourceText = sourceText
        self.sourceLanguage = sourceLanguage
        self.providerName = providerName
        self.badgeLabel = badgeLabel
        self.axFrame = axFrame
    }

    /// Preview snippet prefix (without ellipsis) derived purely from `record.fullTranslation` for consistency verification.
    public var previewPrefixForDiagnostics: String {
        String(record.fullTranslation.prefix(24))
    }

    public var compactTag: String {
        if let badge = badgeLabel, !badge.isEmpty {
            return badge
        }
        return "ChatLingo · \(sourceLanguage.shortLabel)→\(targetLanguage.shortLabel)"
    }

    public var shortTag: String {
        if let badge = badgeLabel, !badge.isEmpty {
            return badge
        }
        return "\(sourceLanguage.shortLabel)→\(targetLanguage.shortLabel)"
    }

    public static func sha256Hex(_ text: String) -> String {
        let digest = SHA256.hash(data: Data(text.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}

/// View model item rendered at an exact local coordinate inside the single unified overlay canvas.
public struct PositionedTranslationBubble: Identifiable, Equatable {
    public var id: String { "\(entry.conversationID)::\(entry.messageID)" }
    public let entry: InlineTranslationEntry
    public let localRect: CGRect
    public let globalAXRect: CGRect
    public let isCompact: Bool

    public init(
        entry: InlineTranslationEntry,
        localRect: CGRect,
        globalAXRect: CGRect,
        isCompact: Bool
    ) {
        self.entry = entry
        self.localRect = localRect
        self.globalAXRect = globalAXRect
        self.isCompact = isCompact
    }

    /// Compares two bubble lists ignoring sub-pixel/1pt Accessibility jitter so unchanged frames never churn SwiftUI.
    public static func practicallyEqual(_ lhs: [PositionedTranslationBubble], _ rhs: [PositionedTranslationBubble], tolerance: CGFloat = 1.5) -> Bool {
        guard lhs.count == rhs.count else { return false }
        for (a, b) in zip(lhs, rhs) {
            if a.entry.conversationID != b.entry.conversationID
                || a.entry.messageID != b.entry.messageID
                || a.entry.translationID != b.entry.translationID
                || a.entry.translationText != b.entry.translationText
                || a.entry.badgeLabel != b.entry.badgeLabel
                || a.entry.direction != b.entry.direction
                || a.isCompact != b.isCompact {
                return false
            }
            if !InlineCardGeometry.rectsPracticallyEqual(a.localRect, b.localRect, tolerance: tolerance)
                || !InlineCardGeometry.rectsPracticallyEqual(a.globalAXRect, b.globalAXRect, tolerance: tolerance) {
                return false
            }
        }
        return true
    }
}

public extension InlineCardGeometry {
    /// Returns true when two rects differ by less than `tolerance` on every edge (filters 0.5–1pt AX jitter).
    static func rectsPracticallyEqual(_ a: CGRect, _ b: CGRect, tolerance: CGFloat = 1.5) -> Bool {
        return abs(a.origin.x - b.origin.x) <= tolerance
            && abs(a.origin.y - b.origin.y) <= tolerance
            && abs(a.size.width - b.size.width) <= tolerance
            && abs(a.size.height - b.size.height) <= tolerance
    }
}

/// Diagnostic counters for overlay lifecycle, hover state transitions, and frame updates.
public struct OverlayLifecycleDiagnostics: Equatable, Sendable {
    public var unifiedPanelCreatedCount: Int = 0
    public var unifiedPanelReusedCount: Int = 0
    public var hoverPanelCreatedCount: Int = 0
    public var hoverPanelReusedCount: Int = 0
    public var panelFrameUpdateCount: Int = 0
    public var bubbleLayoutUpdateCount: Int = 0
    public var skippedNoOpLayoutCount: Int = 0
    public var mouseEnteredCount: Int = 0
    public var mouseExitedCount: Int = 0
    public var expandedCount: Int = 0
    public var collapsedCount: Int = 0
    public var bubbleViewCreatedCount: Int = 0
    public var bubbleViewDestroyedCount: Int = 0
    public var hoverViewCreatedCount: Int = 0
    public var hoverViewDestroyedCount: Int = 0

    public init() {}
}

/// Pure, unit-testable hover state policy that guarantees:
/// - Default state is ALWAYS collapsed (`isHovered == false`).
/// - Initial creation, conversation switch, and active scroll/move suppress accidental expansion.
/// - Expanding requires genuine cursor dwell (`enterDelay`), collapsing uses grace debounce (`exitDelay`).
public struct OverlayHoverPolicy: Sendable {
    public let enterDelay: TimeInterval
    public let exitDelay: TimeInterval
    public let motionSuppressionDuration: TimeInterval

    public private(set) var isHovered: Bool = false
    public private(set) var activeMessageID: String?
    public private(set) var pendingEnterMessageID: String?
    public private(set) var suppressionUntil: TimeInterval = 0

    public init(
        enterDelay: TimeInterval = 0.16,
        exitDelay: TimeInterval = 0.14,
        motionSuppressionDuration: TimeInterval = 0.28
    ) {
        self.enterDelay = enterDelay
        self.exitDelay = exitDelay
        self.motionSuppressionDuration = motionSuppressionDuration
    }

    public mutating func suppressHover(now: TimeInterval) {
        suppressionUntil = max(suppressionUntil, now + motionSuppressionDuration)
        pendingEnterMessageID = nil
    }

    public func isSuppressed(now: TimeInterval) -> Bool {
        return now < suppressionUntil
    }

    public mutating func beginEnterCandidate(_ messageID: String, now: TimeInterval) -> Bool {
        guard !isSuppressed(now: now) else { return false }
        if isHovered && activeMessageID == messageID {
            pendingEnterMessageID = nil
            return false
        }
        if pendingEnterMessageID == messageID {
            return false
        }
        pendingEnterMessageID = messageID
        return true
    }

    public mutating func commitEnter(_ messageID: String, now: TimeInterval) -> Bool {
        guard !isSuppressed(now: now), pendingEnterMessageID == messageID else {
            return false
        }
        pendingEnterMessageID = nil
        isHovered = true
        activeMessageID = messageID
        return true
    }

    public mutating func cancelPendingEnter() {
        pendingEnterMessageID = nil
    }

    public mutating func commitExit() -> String? {
        pendingEnterMessageID = nil
        guard isHovered else { return nil }
        let previous = activeMessageID
        isHovered = false
        activeMessageID = nil
        return previous
    }
}

@MainActor
final class UnifiedOverlayState: ObservableObject {
    @Published var bubbles: [PositionedTranslationBubble] = []
    @Published var canvasSize: CGSize = .zero
    @Published var hoveredMessageID: String?
}

@MainActor
final class HoverExpansionState: ObservableObject {
    @Published var entry: InlineTranslationEntry?
    @Published var copiedFeedback: Bool = false
}

/// AppKit container view using NSTrackingArea so real mouseEntered / mouseExited events on the
/// expanded hover panel are tracked natively without flickering or recreating the NSPanel.
@MainActor
private final class HoverTrackingContainerView: NSView {
    var onMouseEntered: (() -> Void)?
    var onMouseExited: (() -> Void)?
    private var trackingArea: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        onMouseEntered?()
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        onMouseExited?()
    }
}

/// Manages ONE single transparent, borderless, click-through NSPanel covering only WhatsApp's active
/// message list viewport (`messagesViewportFrame`), plus an on-demand interactive hover card NSPanel
/// sized strictly to the hovered bubble so full long translations can be read & copied without ever
/// intercepting WhatsApp scrolling or clicks outside the card.
@MainActor
public final class MessageTranslationOverlayManager {
    private static let logger = Logger(subsystem: "com.chatlingo.macos", category: "InlineOverlay")
    private static let debugLogTextEnabled: Bool = ProcessInfo.processInfo.environment["CHATLINGO_DEBUG_LOG_TEXT"] == "1"

    private var entriesByConversation: [String: [String: InlineTranslationEntry]] = [:]
    private var unifiedPanel: NSPanel?
    private var hoverPanel: NSPanel?
    private var toastPanel: NSPanel?
    private var toastDismissWorkItem: DispatchWorkItem?
    private let overlayState = UnifiedOverlayState()
    private let hoverState = HoverExpansionState()
    private let onCopy: (String) -> Void
    private let onRetranslate: ((InlineTranslationEntry) -> Void)?

    private var activeConversationID: String?
    private var activeGeneration: UInt64 = 0
    private var lastSnapshot: WhatsAppSnapshot?
    private var lastIsWhatsAppVisible: Bool = false
    private var lastViewportAppKitFrame: CGRect = .zero
    private var lastPrimaryScreenHeight: CGFloat = 900.0
    private var lastRenderedAXFrameByID: [String: CGRect] = [:]
    private var hoveredTriggerAppKitRect: CGRect = .zero
    private var hoveredBubbleAXFrame: CGRect = .zero
    private var globalMouseMonitor: Any?
    private var localMouseMonitor: Any?
    private var lastHoverCheckTime: TimeInterval = 0
    private var lastMouseLocation: NSPoint = .zero
    private var isCursorInsideHoverPanel: Bool = false
    private var hoverPolicy = OverlayHoverPolicy()
    private var pendingHoverEnterWorkItem: DispatchWorkItem?
    private var pendingHoverExitWorkItem: DispatchWorkItem?
    private var isEnabled: Bool = true
    private var opacity: Double = 0.95
    public private(set) var diagnostics = OverlayLifecycleDiagnostics()

    public init(
        onCopy: @escaping (String) -> Void = { _ in },
        onRetranslate: ((InlineTranslationEntry) -> Void)? = nil
    ) {
        self.onCopy = onCopy
        self.onRetranslate = onRetranslate
    }

    /// Returns whether the currently active conversation has any translated entries needing live scroll tracking.
    public var hasActiveTranslations: Bool {
        guard let convID = activeConversationID else { return false }
        return !(entriesByConversation[convID]?.isEmpty ?? true)
    }

    /// Immediately isolates a conversation switch: hides old cards, clears AXFrame cache, and bumps generation.
    public func switchConversation(to conversationID: String?, generation: UInt64) {
        guard activeConversationID != conversationID || activeGeneration != generation else { return }
        Self.logger.info("Conversation switch conv=\(self.activeConversationID ?? "none", privacy: .public)->\(conversationID ?? "none", privacy: .public) gen=\(generation); clearing old overlay cards & AX cache")
        activeConversationID = conversationID
        activeGeneration = generation
        lastRenderedAXFrameByID.removeAll()
        hoverPolicy.suppressHover(now: ProcessInfo.processInfo.systemUptime)
        hideAllPanels()
    }

    /// Enables or disables inline translation overlay globally.
    public func setEnabled(_ enabled: Bool) {
        isEnabled = enabled
        Self.logger.info("Unified inline overlay enabled=\(enabled)")
        if !enabled {
            hideAllPanels()
        } else if let snap = lastSnapshot {
            updateLayout(snapshot: snap, isWhatsAppVisible: lastIsWhatsAppVisible, scrollEvent: "toggle_enabled")
        }
    }

    public func setOpacity(_ value: Double) {
        opacity = max(0.60, min(1.0, value))
        if let panel = unifiedPanel, abs(panel.alphaValue - CGFloat(opacity)) > 0.005 {
            panel.alphaValue = CGFloat(opacity)
        }
    }

    /// Registers a translated message bound strictly to its unique conversationID + messageID + generation.
    /// Drops any stale result whose generation no longer matches the active conversation.
    public func upsertTranslation(
        item: TranslationDisplayItem,
        conversationID: String,
        expectedGeneration: UInt64? = nil
    ) {
        if let gen = expectedGeneration, gen != activeGeneration {
            Self.logger.info("Discarded stale translation for conv=\(conversationID.prefix(10), privacy: .public) (gen=\(gen) != activeGen=\(self.activeGeneration))")
            return
        }
        guard let messageID = item.messageID, !messageID.isEmpty else {
            Self.logger.warning("Ignored inline translation upsert: missing messageID")
            return
        }
        var convEntries = entriesByConversation[conversationID] ?? [:]
        let updatedEntry = InlineTranslationEntry(
            conversationID: conversationID,
            messageID: messageID,
            translationID: item.translationID,
            contactName: item.contactName,
            direction: item.direction,
            sourceText: item.sourceText,
            translationText: item.translatedText,
            sourceLanguage: item.sourceLanguage,
            targetLanguage: item.targetLanguage,
            providerID: item.providerID,
            providerName: item.providerName,
            modelID: item.modelID,
            cacheHit: item.cacheHit,
            apiRequestCount: item.apiRequestCount,
            badgeLabel: item.badgeLabel
        )
        convEntries[messageID] = updatedEntry
        entriesByConversation[conversationID] = convEntries
        if hoverState.entry?.messageID == messageID && hoverState.entry?.conversationID == conversationID {
            hoverState.entry = updatedEntry
        }

        let rec = updatedEntry.record
        let previewSample = updatedEntry.previewPrefixForDiagnostics
        let prefixOK = rec.fullTranslation.hasPrefix(previewSample)
        Self.logger.info("OverlayConsistency[Preview] messageID=\(rec.messageID.prefix(12), privacy: .public) translationID=\(rec.translationID.uuidString.prefix(8), privacy: .public) sourceTextHash=\(rec.sourceTextHash.prefix(12), privacy: .public) fullTranslationHash=\(rec.fullTranslationHash.prefix(12), privacy: .public) previewText=\"\(previewSample, privacy: .public)\" hoverText=\"\(rec.fullTranslation.prefix(24), privacy: .public)\" provider=\(rec.provider, privacy: .public) modelID=\(rec.modelID, privacy: .public) cacheHit=\(rec.cacheHit) apiRequestCount=\(rec.apiRequestCount) prefixMatch=\(prefixOK)")

        if let snap = lastSnapshot,
           (snap.conversationID ?? snap.contactName) == conversationID {
            updateLayout(snapshot: snap, isWhatsAppVisible: lastIsWhatsAppVisible, scrollEvent: "translation_ready")
        }
    }

    /// Recomputes every visible translated message's position inside the single unified viewport overlay.
    /// Separates geometry updates from content updates, skips no-op polls, and NEVER falsely triggers or
    /// flickers hover expansion when frames are unchanged.
    public func updateLayout(snapshot: WhatsAppSnapshot, isWhatsAppVisible: Bool, scrollEvent: String = "poll") {
        lastSnapshot = snapshot
        lastIsWhatsAppVisible = isWhatsAppVisible
        let nowUptime = ProcessInfo.processInfo.systemUptime

        let convID = snapshot.conversationID ?? snapshot.contactName
        guard isEnabled,
              isWhatsAppVisible,
              snapshot.isRunning,
              snapshot.isAccessibilityTrusted,
              let convID = convID, !convID.isEmpty,
              snapshot.messagesViewportFrame.width > 120,
              snapshot.messagesViewportFrame.height > 40 else {
            hideAllPanels()
            return
        }

        // Strict conversation isolation: if active conversation changed, clear immediately
        if activeConversationID != convID {
            activeConversationID = convID
            lastRenderedAXFrameByID.removeAll()
            hoverPolicy.suppressHover(now: nowUptime)
            hideAllPanels()
        }

        guard var convEntries = entriesByConversation[convID], !convEntries.isEmpty else {
            hideAllPanels()
            return
        }

        let viewportAX = snapshot.messagesViewportFrame
        let resolvedViewport = InlineCardGeometry.resolveDisplayAndClamp(axRect: viewportAX)
        let viewportAppKit = resolvedViewport.appKitFrame
        lastPrimaryScreenHeight = resolvedViewport.display.primaryScreenHeight
        let allBubbleFrames = snapshot.messages.map(\.axFrame).filter { $0.width > 0 && $0.height > 0 }

        var positioned: [PositionedTranslationBubble] = []
        var placedGlobalRects: [CGRect] = []
        var seenMessageIDsInPass = Set<String>()
        var anyMessageFrameMoved = false

        for msg in snapshot.messages {
            // Prevent duplicate cards for the same messageID
            guard seenMessageIDsInPass.insert(msg.fingerprint).inserted else { continue }
            guard var entry = convEntries[msg.fingerprint] else { continue }
            entry.axFrame = msg.axFrame
            convEntries[msg.fingerprint] = entry

            let estHeight = estimateFullHeight(for: entry, bubbleWidth: msg.axFrame.width, viewportWidth: viewportAX.width)
            let others = allBubbleFrames.filter { $0 != msg.axFrame }

            guard let placement = InlineCardGeometry.computeUnifiedCardPlacement(
                bubbleAXFrame: msg.axFrame,
                direction: msg.direction,
                preferredCardHeight: estHeight,
                viewportAXFrame: viewportAX,
                otherBubbleFrames: others,
                alreadyPlacedGlobalCards: placedGlobalRects,
                verticalGap: 2.0
            ) else {
                continue
            }

            placedGlobalRects.append(placement.globalAXRect)
            positioned.append(PositionedTranslationBubble(
                entry: entry,
                localRect: placement.localRect,
                globalAXRect: placement.globalAXRect,
                isCompact: placement.isCompact
            ))

            let prevAX = lastRenderedAXFrameByID[entry.messageID]
            if prevAX == nil || !InlineCardGeometry.rectsPracticallyEqual(prevAX!, msg.axFrame, tolerance: 1.5) {
                if prevAX != nil {
                    anyMessageFrameMoved = true
                }
                lastRenderedAXFrameByID[entry.messageID] = msg.axFrame
                let axStr = String(format: "(%.0f,%.0f,%.0f,%.0f)", msg.axFrame.origin.x, msg.axFrame.origin.y, msg.axFrame.width, msg.axFrame.height)
                let ovStr = String(format: "(%.0f,%.0f,%.0f,%.0f)", placement.globalAXRect.origin.x, placement.globalAXRect.origin.y, placement.globalAXRect.width, placement.globalAXRect.height)
                Self.logger.info("OverlayDiag[AX] conv=\(convID.prefix(10), privacy: .public) messageID=\(entry.messageID.prefix(10), privacy: .public) dir=\(msg.direction.rawValue, privacy: .public) axFrame=\(axStr, privacy: .public) cardAX=\(ovStr, privacy: .public) event=\(scrollEvent, privacy: .public) isHovered=\(self.hoverPolicy.isHovered) state=\(self.hoverPolicy.isHovered ? "expanded" : "collapsed", privacy: .public)")
            }
        }

        entriesByConversation[convID] = convEntries

        if positioned.isEmpty {
            hideAllPanels()
            return
        }

        let viewportFrameChanged = !InlineCardGeometry.rectsPracticallyEqual(lastViewportAppKitFrame, viewportAppKit, tolerance: 1.5)
        let bubblesChanged = !PositionedTranslationBubble.practicallyEqual(overlayState.bubbles, positioned, tolerance: 1.5)
        let panelWasVisible = unifiedPanel?.isVisible ?? false

        // Fast no-op exit: if panel is already visible and neither viewport nor bubbles actually changed,
        // DO NOT touch NSPanel frame, DO NOT mutate @Published state, and DO NOT reset hover state!
        if panelWasVisible && !viewportFrameChanged && !bubblesChanged {
            diagnostics.skippedNoOpLayoutCount += 1
            return
        }

        let panel = ensureUnifiedPanel(frame: viewportAppKit)
        if viewportFrameChanged {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            panel.setFrame(viewportAppKit, display: false)
            CATransaction.commit()
            lastViewportAppKitFrame = viewportAppKit
            diagnostics.panelFrameUpdateCount += 1
            hoverPolicy.suppressHover(now: nowUptime)
            cancelPendingHoverEnter()
        }

        if bubblesChanged || !panelWasVisible {
            if abs(overlayState.canvasSize.width - viewportAppKit.size.width) > 0.5
                || abs(overlayState.canvasSize.height - viewportAppKit.size.height) > 0.5 {
                overlayState.canvasSize = viewportAppKit.size
            }
            overlayState.bubbles = positioned
            diagnostics.bubbleLayoutUpdateCount += 1
            Self.logger.info("OverlayDiag[Layout] conv=\(convID.prefix(10), privacy: .public) bubbles=\(positioned.count) event=\(scrollEvent, privacy: .public) panelCreated=\(self.diagnostics.unifiedPanelCreatedCount) panelReused=\(self.diagnostics.unifiedPanelReusedCount) frameUpdates=\(self.diagnostics.panelFrameUpdateCount) layoutUpdates=\(self.diagnostics.bubbleLayoutUpdateCount) skippedNoOp=\(self.diagnostics.skippedNoOpLayoutCount) viewCreated=\(self.diagnostics.bubbleViewCreatedCount) viewDestroyed=\(self.diagnostics.bubbleViewDestroyedCount)")
        }

        if abs(panel.alphaValue - CGFloat(opacity)) > 0.005 {
            panel.alphaValue = CGFloat(opacity)
        }
        if !panel.isVisible {
            // Suppress hover briefly when the panel first appears so bubbles never flash expanded on init
            hoverPolicy.suppressHover(now: nowUptime)
            cancelPendingHoverEnter()
            dismissHoverPanel(reason: "panel_initial_show")
            panel.orderFrontRegardless()
        }
        installHoverMonitorsIfNeeded()

        // Only if actual geometry moved (real scroll or window move/resize), suppress accidental new hover
        // and check whether an existing hovered bubble actually moved away from the cursor.
        if viewportFrameChanged || anyMessageFrameMoved {
            hoverPolicy.suppressHover(now: nowUptime)
            cancelPendingHoverEnter()
            if let hoveredID = hoverPolicy.activeMessageID {
                if let matching = positioned.first(where: { $0.entry.messageID == hoveredID }) {
                    let updatedAppKit = InlineCardGeometry.convertAXRectToAppKit(
                        matching.globalAXRect,
                        primaryScreenHeight: lastPrimaryScreenHeight
                    )
                    hoveredTriggerAppKitRect = updatedAppKit
                    let movedSignificantly = !InlineCardGeometry.rectsPracticallyEqual(hoveredBubbleAXFrame, matching.globalAXRect, tolerance: 6.0)
                    if movedSignificantly {
                        hoveredBubbleAXFrame = matching.globalAXRect
                        // Dismiss hover card only when the hovered bubble genuinely scrolled/moved away
                        let cursor = NSEvent.mouseLocation
                        let stillInside = updatedAppKit.insetBy(dx: -8, dy: -8).contains(cursor)
                            || (hoverPanel?.frame.insetBy(dx: -8, dy: -8).contains(cursor) ?? false)
                        if !stillInside {
                            dismissHoverPanel(reason: "real_scroll_moved_away")
                        }
                    }
                } else {
                    dismissHoverPanel(reason: "hovered_bubble_scrolled_offscreen")
                }
            }
        }
    }

    /// Displays a brief, non-activating error toast directly above WhatsApp's composer when auto-send translation fails.
    public func showComposerErrorToast(message: String, composerAXFrame: CGRect) {
        toastDismissWorkItem?.cancel()
        guard composerAXFrame.width > 80 else { return }

        let resolved = InlineCardGeometry.resolveDisplayAndClamp(axRect: composerAXFrame)
        let composerAppKit = resolved.appKitFrame
        let toastW = min(max(composerAppKit.width, 280.0), 460.0)
        let toastH: CGFloat = 34.0
        let frame = NSRect(
            x: composerAppKit.minX,
            y: composerAppKit.maxY + 8.0,
            width: toastW,
            height: toastH
        )

        let panel = toastPanel ?? {
            let p = NSPanel(
                contentRect: frame,
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            p.isFloatingPanel = true
            p.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.floatingWindow)) + 3)
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
            p.isOpaque = false
            p.backgroundColor = .clear
            p.hasShadow = true
            p.ignoresMouseEvents = true
            self.toastPanel = p
            return p
        }()

        panel.setFrame(frame, display: true)
        panel.contentView = NSHostingView(rootView:
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 11))
                    .foregroundColor(.orange)
                Text(message)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundColor(.white)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.black.opacity(0.84))
            .cornerRadius(8)
        )
        panel.orderFrontRegardless()

        let work = DispatchWorkItem { [weak self] in
            self?.toastPanel?.orderOut(nil)
        }
        toastDismissWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 4.0, execute: work)
    }

    /// Displays a lightweight non-activating status pill above the composer while auto-send translation is in flight.
    public func showComposerTranslatingStatus(message: String, composerAXFrame: CGRect) {
        toastDismissWorkItem?.cancel()
        guard composerAXFrame.width > 80 else { return }

        let resolved = InlineCardGeometry.resolveDisplayAndClamp(axRect: composerAXFrame)
        let composerAppKit = resolved.appKitFrame
        let toastW = min(max(composerAppKit.width * 0.65, 200.0), 340.0)
        let toastH: CGFloat = 28.0
        let frame = NSRect(
            x: composerAppKit.minX,
            y: composerAppKit.maxY + 8.0,
            width: toastW,
            height: toastH
        )

        let panel = toastPanel ?? {
            let p = NSPanel(
                contentRect: frame,
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            p.isFloatingPanel = true
            p.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.floatingWindow)) + 3)
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
            p.isOpaque = false
            p.backgroundColor = .clear
            p.hasShadow = true
            p.ignoresMouseEvents = true
            self.toastPanel = p
            return p
        }()

        panel.setFrame(frame, display: true)
        panel.contentView = NSHostingView(rootView:
            HStack(spacing: 6) {
                ProgressView()
                    .controlSize(.mini)
                    .scaleEffect(0.75)
                Text(message)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(.white)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(red: 0.10, green: 0.36, blue: 0.22).opacity(0.90))
            .cornerRadius(8)
        )
        panel.orderFrontRegardless()
    }

    public func hideComposerStatus() {
        toastDismissWorkItem?.cancel()
        toastPanel?.orderOut(nil)
    }

    /// Immediately hides the unified overlay panel and clears visible bubbles.
    public func hideAllPanels() {
        if !overlayState.bubbles.isEmpty {
            overlayState.bubbles = []
        }
        dismissHoverPanel(reason: "hide_all_panels")
        removeHoverMonitors()
        if let panel = unifiedPanel, panel.isVisible {
            panel.orderOut(nil)
        }
    }

    // MARK: - Hover Expansion (Debounced, Real-Cursor-Only, Zero Flicker)

    private func installHoverMonitorsIfNeeded() {
        if globalMouseMonitor == nil {
            lastMouseLocation = NSEvent.mouseLocation
            globalMouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved]) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.handleMouseMoved(NSEvent.mouseLocation)
                }
            }
        }
        if localMouseMonitor == nil {
            localMouseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved]) { [weak self] event in
                Task { @MainActor [weak self] in
                    self?.handleMouseMoved(NSEvent.mouseLocation)
                }
                return event
            }
        }
    }

    private func removeHoverMonitors() {
        cancelPendingHoverEnter()
        cancelPendingHoverExit()
        if let mon = globalMouseMonitor {
            NSEvent.removeMonitor(mon)
            globalMouseMonitor = nil
        }
        if let mon = localMouseMonitor {
            NSEvent.removeMonitor(mon)
            localMouseMonitor = nil
        }
    }

    private func cancelPendingHoverEnter() {
        pendingHoverEnterWorkItem?.cancel()
        pendingHoverEnterWorkItem = nil
        hoverPolicy.cancelPendingEnter()
    }

    private func cancelPendingHoverExit() {
        pendingHoverExitWorkItem?.cancel()
        pendingHoverExitWorkItem = nil
    }

    private func handleMouseMoved(_ screenPoint: NSPoint) {
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastHoverCheckTime >= 0.04 else { return }
        lastHoverCheckTime = now

        // Ignore synthetic mouseMoved events where cursor coordinates did not actually change
        let deltaX = abs(screenPoint.x - lastMouseLocation.x)
        let deltaY = abs(screenPoint.y - lastMouseLocation.y)
        guard deltaX >= 0.5 || deltaY >= 0.5 else { return }
        lastMouseLocation = screenPoint

        guard let panel = unifiedPanel, panel.isVisible, !overlayState.bubbles.isEmpty else {
            dismissHoverPanel(reason: "unified_panel_hidden")
            return
        }

        // Keep expanded hover panel open while cursor is inside hoverPanel or its trigger bubble
        if let hp = hoverPanel, hp.isVisible, hoverPolicy.isHovered {
            if isCursorInsideHoverPanel
                || hp.frame.insetBy(dx: -10, dy: -10).contains(screenPoint)
                || hoveredTriggerAppKitRect.insetBy(dx: -6, dy: -6).contains(screenPoint) {
                cancelPendingHoverExit()
                return
            }
        }

        // Never trigger new hover expansion during motion/creation suppression window
        if hoverPolicy.isSuppressed(now: now) {
            cancelPendingHoverEnter()
            return
        }

        // Hit-test visible translation cards in AppKit screen coordinates
        for bubble in overlayState.bubbles {
            let appKitRect = InlineCardGeometry.convertAXRectToAppKit(
                bubble.globalAXRect,
                primaryScreenHeight: lastPrimaryScreenHeight
            )
            if appKitRect.contains(screenPoint) {
                cancelPendingHoverExit()
                if hoverPolicy.isHovered && hoverPolicy.activeMessageID == bubble.entry.messageID {
                    return
                }
                scheduleHoverEnter(for: bubble, anchorAppKitRect: appKitRect, now: now)
                return
            }
        }

        // Cursor is outside all bubbles and outside hover panel -> debounce exit
        cancelPendingHoverEnter()
        if hoverPolicy.isHovered {
            scheduleHoverExit(reason: "cursor_left_bubble_and_panel")
        }
    }

    private func scheduleHoverEnter(for bubble: PositionedTranslationBubble, anchorAppKitRect: CGRect, now: TimeInterval) {
        let messageID = bubble.entry.messageID
        guard hoverPolicy.beginEnterCandidate(messageID, now: now) else { return }
        pendingHoverEnterWorkItem?.cancel()
        diagnostics.mouseEnteredCount += 1
        Self.logger.info("OverlayDiag[Hover] mouseEntered conv=\(bubble.entry.conversationID.prefix(10), privacy: .public) messageID=\(messageID.prefix(10), privacy: .public) isHovered=\(self.hoverPolicy.isHovered) state=pending_expand enterCount=\(self.diagnostics.mouseEnteredCount)")

        let work = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            self.pendingHoverEnterWorkItem = nil
            let commitNow = ProcessInfo.processInfo.systemUptime
            guard let panel = self.unifiedPanel, panel.isVisible else {
                self.hoverPolicy.cancelPendingEnter()
                return
            }
            // Re-verify cursor is STILL inside this exact bubble after dwell delay
            let currentCursor = NSEvent.mouseLocation
            guard let liveBubble = self.overlayState.bubbles.first(where: { $0.entry.messageID == messageID }) else {
                self.hoverPolicy.cancelPendingEnter()
                return
            }
            let liveAppKitRect = InlineCardGeometry.convertAXRectToAppKit(
                liveBubble.globalAXRect,
                primaryScreenHeight: self.lastPrimaryScreenHeight
            )
            guard liveAppKitRect.insetBy(dx: -4, dy: -4).contains(currentCursor) else {
                self.hoverPolicy.cancelPendingEnter()
                return
            }
            guard self.hoverPolicy.commitEnter(messageID, now: commitNow) else { return }
            self.showHoverPanel(for: liveBubble.entry, anchorAppKitRect: liveAppKitRect, bubbleAXRect: liveBubble.globalAXRect)
        }
        pendingHoverEnterWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + hoverPolicy.enterDelay, execute: work)
    }

    private func scheduleHoverExit(reason: String) {
        guard pendingHoverExitWorkItem == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            self.pendingHoverExitWorkItem = nil
            let cursor = NSEvent.mouseLocation
            if let hp = self.hoverPanel, hp.isVisible {
                if self.isCursorInsideHoverPanel
                    || hp.frame.insetBy(dx: -10, dy: -10).contains(cursor)
                    || self.hoveredTriggerAppKitRect.insetBy(dx: -6, dy: -6).contains(cursor) {
                    return
                }
            }
            self.diagnostics.mouseExitedCount += 1
            self.dismissHoverPanel(reason: reason)
        }
        pendingHoverExitWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + hoverPolicy.exitDelay, execute: work)
    }

    private func showHoverPanel(for entry: InlineTranslationEntry, anchorAppKitRect: CGRect, bubbleAXRect: CGRect) {
        // Always fetch the single authoritative TranslationRecord from entriesByConversation[convID][messageID]
        let authoritative = entriesByConversation[entry.conversationID]?[entry.messageID] ?? entry
        let rec = authoritative.record
        let previewBubble = overlayState.bubbles.first(where: { $0.entry.messageID == rec.messageID })
        let previewRec = previewBubble?.entry.record ?? rec
        let hoverText = rec.fullTranslation
        let previewText = previewBubble?.entry.previewPrefixForDiagnostics ?? authoritative.previewPrefixForDiagnostics
        let consistent = (previewRec.messageID == rec.messageID)
            && (previewRec.translationID == rec.translationID)
            && (previewRec.fullTranslationHash == rec.fullTranslationHash)
            && hoverText.hasPrefix(previewText)

        if !consistent {
            Self.logger.error("OverlayConsistency[MISMATCH] previewMsg=\(previewRec.messageID.prefix(12), privacy: .public) hoverMsg=\(rec.messageID.prefix(12), privacy: .public) previewTID=\(previewRec.translationID.uuidString.prefix(8), privacy: .public) hoverTID=\(rec.translationID.uuidString.prefix(8), privacy: .public) previewHash=\(previewRec.fullTranslationHash.prefix(12), privacy: .public) hoverHash=\(rec.fullTranslationHash.prefix(12), privacy: .public)")
        } else {
            Self.logger.info("OverlayConsistency[Hover] messageID=\(rec.messageID.prefix(12), privacy: .public) translationID=\(rec.translationID.uuidString.prefix(8), privacy: .public) sourceTextHash=\(rec.sourceTextHash.prefix(12), privacy: .public) fullTranslationHash=\(rec.fullTranslationHash.prefix(12), privacy: .public) previewText=\"\(previewText, privacy: .public)\" hoverText=\"\(hoverText.prefix(24), privacy: .public)\" provider=\(rec.provider, privacy: .public) modelID=\(rec.modelID, privacy: .public) cacheHit=\(rec.cacheHit) apiRequestCount=\(rec.apiRequestCount) exactMatch=true")
        }

        overlayState.hoveredMessageID = rec.messageID
        hoveredTriggerAppKitRect = anchorAppKitRect
        hoveredBubbleAXFrame = bubbleAXRect
        hoverState.entry = authoritative
        hoverState.copiedFeedback = false

        let maxW: CGFloat = 420.0
        let width = min(max(anchorAppKitRect.width + 48.0, 260.0), maxW)
        let font = NSFont.systemFont(ofSize: 13.0, weight: .regular)
        let bounding = (hoverText as NSString).boundingRect(
            with: NSSize(width: width - 24.0, height: 600.0),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: font]
        )
        let height = max(72.0, min(320.0, ceil(bounding.height) + 46.0))

        // Position directly over/aligned with the hovered card, clamped inside its screen visibleFrame
        let targetScreen = NSScreen.screens.first(where: { $0.frame.contains(CGPoint(x: anchorAppKitRect.midX, y: anchorAppKitRect.midY)) })
            ?? NSScreen.main
        let vis = targetScreen?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)

        let rawX = (entry.direction == .outgoing) ? (anchorAppKitRect.maxX - width) : anchorAppKitRect.minX
        let clampedX = min(max(vis.minX + 8.0, rawX), vis.maxX - width - 8.0)
        // Prefer expanding downward from the card's top; flip upward if near bottom of screen
        var y = anchorAppKitRect.maxY - height
        if y < vis.minY + 8.0 {
            y = min(vis.maxY - height - 8.0, anchorAppKitRect.minY)
        }
        let frame = NSRect(x: clampedX, y: y, width: width, height: height)

        let hp = ensureHoverPanel(frame: frame)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        hp.setFrame(frame, display: false)
        CATransaction.commit()
        if !hp.isVisible {
            hp.orderFrontRegardless()
        }
        diagnostics.expandedCount += 1
        Self.logger.info("OverlayDiag[Hover] expanded conv=\(entry.conversationID.prefix(10), privacy: .public) messageID=\(entry.messageID.prefix(10), privacy: .public) isHovered=true state=expanded hoverCreated=\(self.diagnostics.hoverPanelCreatedCount) hoverReused=\(self.diagnostics.hoverPanelReusedCount) expandedCount=\(self.diagnostics.expandedCount)")
    }

    private func dismissHoverPanel(reason: String) {
        cancelPendingHoverEnter()
        cancelPendingHoverExit()
        isCursorInsideHoverPanel = false
        let previousID = hoverPolicy.commitExit()
        if overlayState.hoveredMessageID != nil {
            overlayState.hoveredMessageID = nil
        }
        hoveredTriggerAppKitRect = .zero
        hoveredBubbleAXFrame = .zero
        if let hp = hoverPanel, hp.isVisible {
            hp.orderOut(nil)
        }
        if let prev = previousID {
            diagnostics.collapsedCount += 1
            Self.logger.info("OverlayDiag[Hover] collapsed conv=\(self.activeConversationID?.prefix(10) ?? "none", privacy: .public) messageID=\(prev.prefix(10), privacy: .public) isHovered=false state=collapsed reason=\(reason, privacy: .public) collapsedCount=\(self.diagnostics.collapsedCount) exitCount=\(self.diagnostics.mouseExitedCount)")
        }
    }

    private func ensureHoverPanel(frame: NSRect) -> NSPanel {
        if let existing = hoverPanel {
            diagnostics.hoverPanelReusedCount += 1
            return existing
        }
        let panel = NSPanel(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isFloatingPanel = true
        panel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.floatingWindow)) + 2)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.hidesOnDeactivate = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        // Interactive ONLY inside this compact hovered card so the user can scroll long text and click Copy
        panel.ignoresMouseEvents = false

        let container = HoverTrackingContainerView(frame: NSRect(origin: .zero, size: frame.size))
        container.autoresizingMask = [.width, .height]
        container.onMouseEntered = { [weak self] in
            guard let self = self else { return }
            self.isCursorInsideHoverPanel = true
            self.cancelPendingHoverExit()
            self.diagnostics.mouseEnteredCount += 1
            Self.logger.info("OverlayDiag[HoverPanel] mouseEntered messageID=\(self.hoverPolicy.activeMessageID?.prefix(10) ?? "none", privacy: .public) isHovered=\(self.hoverPolicy.isHovered)")
        }
        container.onMouseExited = { [weak self] in
            guard let self = self else { return }
            self.isCursorInsideHoverPanel = false
            Self.logger.info("OverlayDiag[HoverPanel] mouseExited messageID=\(self.hoverPolicy.activeMessageID?.prefix(10) ?? "none", privacy: .public) isHovered=\(self.hoverPolicy.isHovered)")
            if self.hoverPolicy.isHovered {
                self.scheduleHoverExit(reason: "tracking_area_mouse_exited")
            }
        }

        let hosting = NSHostingView(rootView: HoverFullTranslationView(
            state: hoverState,
            onCopy: { [weak self] text in
                self?.onCopy(text)
                self?.hoverState.copiedFeedback = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                    self?.hoverState.copiedFeedback = false
                }
            },
            onRetranslate: onRetranslate.map { handler in
                { entry in handler(entry) }
            },
            onAppearEvent: { [weak self] in
                self?.diagnostics.hoverViewCreatedCount += 1
            },
            onDisappearEvent: { [weak self] in
                self?.diagnostics.hoverViewDestroyedCount += 1
            }
        ))
        hosting.frame = container.bounds
        hosting.autoresizingMask = [.width, .height]
        container.addSubview(hosting)

        panel.contentView = container
        self.hoverPanel = panel
        diagnostics.hoverPanelCreatedCount += 1
        Self.logger.info("OverlayDiag[Panel] Created reusable hover NSPanel count=\(self.diagnostics.hoverPanelCreatedCount)")
        return panel
    }

    // MARK: - Private Helpers

    private func ensureUnifiedPanel(frame: NSRect) -> NSPanel {
        if let existing = unifiedPanel {
            diagnostics.unifiedPanelReusedCount += 1
            return existing
        }

        let panel = NSPanel(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isFloatingPanel = true
        panel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.floatingWindow)) + 1)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.hidesOnDeactivate = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        // Strictly click-through so WhatsApp mouse clicks, scrolling, and text selection are NEVER intercepted
        panel.ignoresMouseEvents = true
        panel.contentView = NSHostingView(rootView: UnifiedInlineOverlayView(
            state: overlayState,
            onBubbleAppear: { [weak self] in
                self?.diagnostics.bubbleViewCreatedCount += 1
            },
            onBubbleDisappear: { [weak self] in
                self?.diagnostics.bubbleViewDestroyedCount += 1
            }
        ))

        self.unifiedPanel = panel
        diagnostics.unifiedPanelCreatedCount += 1
        Self.logger.info("OverlayDiag[Panel] Created single unified click-through NSPanel count=\(self.diagnostics.unifiedPanelCreatedCount)")
        return panel
    }

    private func estimateFullHeight(for entry: InlineTranslationEntry, bubbleWidth: CGFloat, viewportWidth: CGFloat) -> CGFloat {
        let maxAllowedWidth = max(160.0, min(420.0, viewportWidth - 28.0))
        let width = min(max(bubbleWidth, 168.0), maxAllowedWidth)
        let textWidth = max(110.0, width - 18.0)

        let font = NSFont.systemFont(ofSize: 12.0, weight: .regular)
        let bounding = (entry.translationText as NSString).boundingRect(
            with: NSSize(width: textWidth, height: 36.0),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: font]
        )
        // P2: 1 line (~32pt) preferred, max 2 lines (48pt); hover expands full text
        return max(32.0, min(48.0, ceil(bounding.height) + 16.0))
    }
}

/// Single transparent canvas clipped strictly to WhatsApp's message list viewport.
/// Renders each translated bubble independently at its own AXFrame-derived position without implicit fade animations.
struct UnifiedInlineOverlayView: View {
    @ObservedObject var state: UnifiedOverlayState
    var onBubbleAppear: (() -> Void)? = nil
    var onBubbleDisappear: (() -> Void)? = nil

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.clear
            ForEach(state.bubbles) { bubble in
                InlineMessageBubbleView(
                    bubble: bubble,
                    isHovered: state.hoveredMessageID == bubble.entry.messageID
                )
                .frame(width: bubble.localRect.width, height: bubble.localRect.height, alignment: .topLeading)
                .offset(x: bubble.localRect.minX, y: bubble.localRect.minY)
                .onAppear { onBubbleAppear?() }
                .onDisappear { onBubbleDisappear?() }
            }
        }
        .frame(width: state.canvasSize.width, height: state.canvasSize.height, alignment: .topLeading)
        .clipped()
        .transaction { $0.animation = nil }
    }
}

/// Minimal WhatsApp-styled compact translation bubble anchored beneath/adjacent to a single message.
/// Default collapsed state: max 2 lines with tail ellipsis, light green border, no scrollbar, no Copy button.
struct InlineMessageBubbleView: View {
    let bubble: PositionedTranslationBubble
    let isHovered: Bool

    private var fillColor: Color {
        if bubble.entry.direction == .outgoing {
            // Soft low-saturation WhatsApp outgoing green
            return Color(red: 0.85, green: 0.96, blue: 0.84).opacity(0.94)
        } else {
            // Soft low-saturation mint-white harmonizing with incoming white bubbles
            return Color(red: 0.92, green: 0.97, blue: 0.93).opacity(0.95)
        }
    }

    private var strokeColor: Color {
        if isHovered {
            return Color(red: 0.16, green: 0.56, blue: 0.30).opacity(0.95)
        }
        if bubble.entry.direction == .outgoing {
            return Color(red: 0.56, green: 0.78, blue: 0.55).opacity(0.65)
        } else {
            return Color(red: 0.66, green: 0.81, blue: 0.69).opacity(0.65)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(bubble.entry.translationText)
                .font(.system(size: bubble.isCompact ? 11.5 : 12.0))
                .foregroundColor(Color(red: 0.10, green: 0.15, blue: 0.12))
                .lineLimit(2)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)

            HStack {
                Spacer()
                Text(bubble.isCompact ? bubble.entry.shortTag : bubble.entry.compactTag)
                    .font(.system(size: 8.5, weight: .medium))
                    .foregroundColor(Color(red: 0.24, green: 0.46, blue: 0.30))
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .clipped()
        .background(fillColor)
        .cornerRadius(8)
        .overlay(
            RoundedRectangle(cornerRadius: 9)
                .stroke(strokeColor, lineWidth: isHovered ? 1.25 : 0.75)
        )
        .shadow(color: Color.black.opacity(0.07), radius: 2, x: 0, y: 1)
    }
}

/// Interactive hover expansion card shown ONLY while genuinely hovering a translation bubble,
/// allowing full reading of long group-chat translations and one-click Copy.
struct HoverFullTranslationView: View {
    @ObservedObject var state: HoverExpansionState
    let onCopy: (String) -> Void
    var onRetranslate: ((InlineTranslationEntry) -> Void)? = nil
    var onAppearEvent: (() -> Void)? = nil
    var onDisappearEvent: (() -> Void)? = nil

    var body: some View {
        if let entry = state.entry {
            VStack(alignment: .leading, spacing: 6) {
                ScrollView(.vertical, showsIndicators: true) {
                    Text(entry.translationText)
                        .font(.system(size: 13))
                        .foregroundColor(Color(red: 0.08, green: 0.13, blue: 0.10))
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }

                Divider().opacity(0.5)

                HStack(spacing: 6) {
                    Text(entry.compactTag)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundColor(Color(red: 0.22, green: 0.45, blue: 0.29))
                        .lineLimit(1)
                    Spacer()
                    if let retranslate = onRetranslate {
                        Button(action: { retranslate(entry) }) {
                            HStack(spacing: 3) {
                                Image(systemName: "arrow.clockwise")
                                    .font(.system(size: 9.5))
                                Text("重新翻译")
                                    .font(.system(size: 10.5, weight: .medium))
                            }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    }
                    Button(action: { onCopy(entry.translationText) }) {
                        HStack(spacing: 3) {
                            Image(systemName: state.copiedFeedback ? "checkmark" : "doc.on.doc")
                                .font(.system(size: 10))
                            Text(state.copiedFeedback ? "已复制" : "复制译文")
                                .font(.system(size: 10.5, weight: .medium))
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(
                entry.direction == .outgoing
                    ? Color(red: 0.87, green: 0.97, blue: 0.86)
                    : Color(red: 0.95, green: 0.99, blue: 0.96)
            )
            .cornerRadius(10)
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .stroke(Color(red: 0.22, green: 0.56, blue: 0.32).opacity(0.75), lineWidth: 1.0)
            )
            .onAppear { onAppearEvent?() }
            .onDisappear { onDisappearEvent?() }
        }
    }
}
