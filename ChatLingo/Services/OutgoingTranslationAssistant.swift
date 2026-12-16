import Foundation
import AppKit
import ChatLingoShared

/// Draft preview awaiting explicit user confirmation before replacing text or copying to clipboard.
public struct OutgoingDraftPreview: Equatable, Sendable {
    public let contactName: String
    public let sourceText: String
    public let translatedText: String
    public let sourceLanguage: LanguageCode
    public let targetLanguage: LanguageCode
    public let providerName: String
    public let cameFromSelection: Bool

    public init(
        contactName: String,
        sourceText: String,
        translatedText: String,
        sourceLanguage: LanguageCode,
        targetLanguage: LanguageCode,
        providerName: String,
        cameFromSelection: Bool
    ) {
        self.contactName = contactName
        self.sourceText = sourceText
        self.translatedText = translatedText
        self.sourceLanguage = sourceLanguage
        self.targetLanguage = targetLanguage
        self.providerName = providerName
        self.cameFromSelection = cameFromSelection
    }
}

/// Outcome of applying a confirmed outgoing translation.
public enum ApplyTranslationOutcome: Equatable, Sendable {
    case replacedViaAccessibility
    case copiedToClipboardForManualPaste
}

/// Translates the user's Chinese (or other language) draft into the contact's language.
/// Safety rule: NEVER sends any WhatsApp message automatically; always requires user confirmation.
public final class OutgoingTranslationAssistant: @unchecked Sendable {
    private let inspector: WhatsAppInspector
    private let translationService: TranslationService
    private let sqliteStore: SQLiteStore
    private let settingsProvider: @Sendable () -> AppSettings

    /// Temporarily retains the original Chinese draft in memory ONLY so the user can restore it.
    /// Never persisted to disk.
    private let lock = NSLock()
    private var _lastReplacedOriginalDraft: String?

    public var lastReplacedOriginalDraft: String? {
        lock.lock()
        defer { lock.unlock() }
        return _lastReplacedOriginalDraft
    }

    public init(
        inspector: WhatsAppInspector,
        translationService: TranslationService,
        sqliteStore: SQLiteStore,
        settingsProvider: @escaping @Sendable () -> AppSettings
    ) {
        self.inspector = inspector
        self.translationService = translationService
        self.sqliteStore = sqliteStore
        self.settingsProvider = settingsProvider
    }

    /// Resolves the default outgoing target language for a given contact.
    /// Rule: If contact's detected/saved primary language is e.g. Japanese, translate Chinese -> Japanese;
    /// otherwise default to English (or user's configured default).
    public func recommendedTargetLanguage(forContact contact: String?) -> LanguageCode {
        if let contact = contact, !contact.isEmpty,
           let preferred = sqliteStore.preferredLanguage(forContact: contact),
           preferred != .zhCN {
            return preferred
        }
        return settingsProvider().defaultOutgoingTargetLanguage
    }

    /// Reads the FULL WhatsApp composer draft (or explicit/clipboard fallback) and produces a translation preview.
    /// On translation failure, throws without modifying WhatsApp's input box so original Chinese stays intact.
    public func prepareDraftPreview(
        explicitText: String? = nil,
        targetLanguageOverride: LanguageCode? = nil
    ) async throws -> OutgoingDraftPreview {
        let composer = inspector.readComposerText()
        let contactName = composer.contactName ?? "当前聊天"

        let sourceText: String
        if let explicit = explicitText?.trimmingCharacters(in: .whitespacesAndNewlines), !explicit.isEmpty {
            sourceText = explicit
        } else if let draft = composer.draftText?.trimmingCharacters(in: .whitespacesAndNewlines), !draft.isEmpty {
            // Mandatory rule: always read the full composer draft so replacement leaves zero Chinese residue
            sourceText = draft
        } else if let selected = composer.selectedText?.trimmingCharacters(in: .whitespacesAndNewlines), !selected.isEmpty {
            sourceText = selected
        } else if let clip = NSPasteboard.general.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines), !clip.isEmpty {
            sourceText = clip
        } else {
            throw TranslationError.emptyInput
        }

        let detectedSource = await translationService.detectLanguage(text: sourceText) ?? .zhCN
        let targetLanguage: LanguageCode
        if let explicitTarget = targetLanguageOverride {
            targetLanguage = explicitTarget
        } else if detectedSource == .zhCN {
            // Chinese draft -> contact's language (default English: ZH -> EN)
            targetLanguage = recommendedTargetLanguage(forContact: contactName)
        } else {
            // English / foreign draft -> Simplified Chinese (EN -> ZH)
            targetLanguage = .zhCN
        }

        if detectedSource == targetLanguage {
            throw TranslationError.sameLanguage(detectedSource)
        }

        let result = try await translationService.translate(
            text: sourceText,
            sourceLanguage: detectedSource,
            targetLanguage: targetLanguage
        )

        return OutgoingDraftPreview(
            contactName: contactName,
            sourceText: result.sourceText,
            translatedText: result.translatedText,
            sourceLanguage: result.sourceLanguage,
            targetLanguage: result.targetLanguage,
            providerName: result.providerName,
            cameFromSelection: false
        )
    }

    /// Replaces the ENTIRE WhatsApp input box with the confirmed translation so no original Chinese remains.
    /// Retains the original Chinese ONLY in memory for one-click restore.
    /// NEVER clicks WhatsApp's Send button or simulates Return.
    public func applyConfirmedTranslation(_ preview: OutgoingDraftPreview) -> ApplyTranslationOutcome {
        lock.lock()
        _lastReplacedOriginalDraft = preview.sourceText
        lock.unlock()

        let settings = settingsProvider()
        let item = TranslationDisplayItem(
            contactName: preview.contactName,
            sourceText: preview.sourceText,
            translatedText: preview.translatedText,
            sourceLanguage: preview.sourceLanguage,
            targetLanguage: preview.targetLanguage,
            providerName: preview.providerName,
            direction: .outgoing
        )
        sqliteStore.saveHistoryItem(item, historyEnabled: settings.saveHistoryEnabled)

        if inspector.replaceFullComposerText(preview.translatedText) {
            return .replacedViaAccessibility
        }

        // Safe fallback: place full translated text on clipboard so user can press ⌘A then ⌘V (zero Chinese residue)
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(preview.translatedText, forType: .string)
        return .copiedToClipboardForManualPaste
    }

    /// Restores the in-memory original Chinese draft back into WhatsApp's input box (or clipboard fallback).
    public func restoreOriginalDraft() -> ApplyTranslationOutcome? {
        guard let original = lastReplacedOriginalDraft else { return nil }
        if inspector.replaceFullComposerText(original) {
            return .replacedViaAccessibility
        }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(original, forType: .string)
        return .copiedToClipboardForManualPaste
    }

    public func clearInMemoryOriginalDraft() {
        lock.lock()
        _lastReplacedOriginalDraft = nil
        lock.unlock()
    }
}
