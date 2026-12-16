import Foundation
import Testing
@testable import ChatLingoCore

@Suite("ChatLingo Core Tests")
struct ChatLingoTests {

    @Test("Redaction never leaks full chat message")
    func redactionDoesNotLeakFullMessage() {
        let secret = "Hello, please send me the invoice tomorrow morning"
        let redacted = AccessibilityHelper.redactForLog(secret)
        #expect(!redacted.contains("invoice"))
        #expect(redacted.contains("len:\(secret.count)"))
    }

    @Test("Offline language detection supports zh-CN, en, ja, ko, si, ta")
    func offlineLanguageDetection() {
        #expect(OfflineLanguageDetector.detect("你好，请问明天有空吗？") == .zhCN)
        #expect(OfflineLanguageDetector.detect("Hello, how are you doing today?") == .en)
        #expect(OfflineLanguageDetector.detect("こんにちは、お元気ですか？") == .ja)
        #expect(OfflineLanguageDetector.detect("안녕하세요, 오늘 시간 괜찮으세요?") == .ko)
        #expect(OfflineLanguageDetector.detect("ආයුබෝවන්, කොහොමද?") == .si)
        #expect(OfflineLanguageDetector.detect("வணக்கம், எப்படி இருக்கிறீர்கள்?") == .ta)
    }

    @Test("IncomingMessageMonitor deduplicates history, scrolls, outgoing, and unreliable direction")
    func incomingMonitorDeduplicationAndSafety() {
        let tempDB = NSTemporaryDirectory() + "chatlingo_test_\(UUID().uuidString).sqlite3"
        let store = SQLiteStore(dbPath: tempDB)
        defer { try? FileManager.default.removeItem(atPath: tempDB) }

        let service = TranslationService(settingsProvider: { AppSettings() })
        let monitor = IncomingMessageMonitor(
            inspector: WhatsAppInspector(),
            translationService: service,
            sqliteStore: store,
            settingsProvider: { AppSettings() }
        )

        let m1 = WhatsAppMessage(contactName: "Alice", text: "Old history message", direction: .incoming)
        let m2 = WhatsAppMessage(contactName: "Alice", text: "My old reply", direction: .outgoing)

        // Initial load: MUST NOT translate history
        let initial = monitor.processSnapshotMessages(contactName: "Alice", messages: [m1, m2], directionReliable: true)
        #expect(initial.isEmpty)

        // Scroll / duplicate snapshot: MUST NOT re-translate
        let duplicate = monitor.processSnapshotMessages(contactName: "Alice", messages: [m1, m2], directionReliable: true)
        #expect(duplicate.isEmpty)

        // New outgoing message: MUST NOT be treated as incoming
        let m3Out = WhatsAppMessage(contactName: "Alice", text: "I just sent this", direction: .outgoing)
        let afterOut = monitor.processSnapshotMessages(contactName: "Alice", messages: [m1, m2, m3Out], directionReliable: true)
        #expect(afterOut.isEmpty)

        // New incoming message: MUST be returned once
        let m4In = WhatsAppMessage(contactName: "Alice", text: "Are we meeting at 3pm?", direction: .incoming)
        let afterIn = monitor.processSnapshotMessages(contactName: "Alice", messages: [m1, m2, m3Out, m4In], directionReliable: true)
        #expect(afterIn.count == 1)
        #expect(afterIn.first?.text == "Are we meeting at 3pm?")

        // Unreliable direction: MUST block auto-translation
        let m5Unknown = WhatsAppMessage(contactName: "Alice", text: "Ambiguous bubble", direction: .incoming)
        let blocked = monitor.processSnapshotMessages(contactName: "Alice", messages: [m1, m2, m3Out, m4In, m5Unknown], directionReliable: false)
        #expect(blocked.isEmpty)
    }

    @Test("SQLite privacy default, contact language routing, and in-memory original Chinese restore")
    func sqlitePrivacyDefaultAndOutgoingRestore() {
        let tempDB = NSTemporaryDirectory() + "chatlingo_privacy_\(UUID().uuidString).sqlite3"
        let store = SQLiteStore(dbPath: tempDB)
        defer { try? FileManager.default.removeItem(atPath: tempDB) }

        let item = TranslationDisplayItem(
            contactName: "Kenji",
            sourceText: "こんにちは",
            translatedText: "你好",
            sourceLanguage: .ja,
            targetLanguage: .zhCN,
            providerName: "Test",
            direction: .incoming
        )

        // History disabled by default -> MUST NOT save
        store.saveHistoryItem(item, historyEnabled: false)
        #expect(store.fetchRecentHistory().isEmpty)

        // History explicitly enabled -> saves and clears cleanly
        store.saveHistoryItem(item, historyEnabled: true)
        #expect(store.fetchRecentHistory().count == 1)
        store.clearHistory()
        #expect(store.fetchRecentHistory().isEmpty)

        // Contact language preference drives outgoing recommendation
        store.setPreferredLanguage(.ja, forContact: "Kenji")
        let assistant = OutgoingTranslationAssistant(
            inspector: WhatsAppInspector(),
            translationService: TranslationService(settingsProvider: { AppSettings() }),
            sqliteStore: store,
            settingsProvider: { AppSettings() }
        )
        #expect(assistant.recommendedTargetLanguage(forContact: "Kenji") == .ja)
        #expect(assistant.recommendedTargetLanguage(forContact: "NewContact") == .en)

        // Confirming outgoing translation keeps original Chinese ONLY in memory for restore
        let preview = OutgoingDraftPreview(
            contactName: "Kenji",
            sourceText: "明天下午三点见",
            translatedText: "See you tomorrow at 3 PM",
            sourceLanguage: .zhCN,
            targetLanguage: .en,
            providerName: "Test",
            cameFromSelection: false
        )
        _ = assistant.applyConfirmedTranslation(preview)
        #expect(assistant.lastReplacedOriginalDraft == "明天下午三点见")
        #expect(store.fetchRecentHistory().isEmpty) // default saveHistoryEnabled=false -> not persisted to disk
        #expect(assistant.restoreOriginalDraft() != nil)
        assistant.clearInMemoryOriginalDraft()
        #expect(assistant.lastReplacedOriginalDraft == nil)
    }

    @Test("LibreTranslate offline mode blocks remote hosts")
    func libreTranslateOfflineModeBlocksRemoteHost() async {
        let provider = LibreTranslateProvider(
            endpointProvider: { "https://libretranslate.com" },
            offlineModeProvider: { true },
            apiKeyProvider: { nil }
        )
        do {
            _ = try await provider.translate(text: "Hello", sourceLanguage: .en, targetLanguage: .zhCN)
            Issue.record("Expected offlineModeBlocked error")
        } catch let error as TranslationError {
            if case .offlineModeBlocked = error {
                // expected
            } else {
                Issue.record("Unexpected TranslationError: \(error)")
            }
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
    }
}
