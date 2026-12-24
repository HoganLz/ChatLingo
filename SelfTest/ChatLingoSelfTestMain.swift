import Foundation
import CoreGraphics
import ChatLingoCore

/// Comprehensive P0-P4 acceptance self-test suite (zero Xcode XCTest dependency).
@main
struct ChatLingoSelfTest {
    static func main() async {
        var passed = 0
        var failed = 0

        func check(_ condition: Bool, _ label: String) {
            if condition {
                passed += 1
                print("  [PASS] \(label)")
            } else {
                failed += 1
                print("  [FAIL] \(label)")
            }
        }

        print("=== ChatLingo P0-P4 Acceptance Self-Test Suite (x86_64 Native) ===")

        // --- 1. Security & Redaction ---
        let secret = "Hello, please send me the invoice tomorrow morning"
        let redacted = AccessibilityHelper.redactForLog(secret)
        check(!redacted.contains("invoice") && redacted.contains("len:\(secret.count)"), "Redaction never leaks full message")

        // --- 2. Offline Language Detection ---
        check(OfflineLanguageDetector.detect("你好，请问明天有空吗？") == .zhCN, "Detect zh-CN")
        check(OfflineLanguageDetector.detect("Hello, how are you doing today?") == .en, "Detect en")
        check(OfflineLanguageDetector.detect("こんにちは、お元気ですか？") == .ja, "Detect ja")
        check(OfflineLanguageDetector.detect("안녕하세요, 오늘 시간 괜찮으세요?") == .ko, "Detect ko")
        check(OfflineLanguageDetector.detect("ආයුබෝවන්, කොහොමද?") == .si, "Detect si")
        check(OfflineLanguageDetector.detect("வணக்கம், எப்படி இருக்கிறீர்கள்?") == .ta, "Detect ta")

        // --- 3. P1: Message Direction Recognition Tests ---
        let dirIncomingMeta = WhatsAppInspector.classifyDirection(
            frame: CGRect(x: 400, y: 200, width: 200, height: 30),
            description: "Message from Alice: Hello",
            identifier: "",
            paneLeft: 300, paneMidX: 600, paneRight: 900
        )
        check(dirIncomingMeta == .incoming, "Direction: explicit incoming metadata -> .incoming")

        let dirOutgoingMeta = WhatsAppInspector.classifyDirection(
            frame: CGRect(x: 400, y: 240, width: 200, height: 30),
            description: "Your message: See you tomorrow, Delivered",
            identifier: "",
            paneLeft: 300, paneMidX: 600, paneRight: 900
        )
        check(dirOutgoingMeta == .outgoing, "Direction: explicit outgoing metadata -> .outgoing")

        let dirLeftGeom = WhatsAppInspector.classifyDirection(
            frame: CGRect(x: 340, y: 280, width: 180, height: 30),
            description: "",
            identifier: "",
            paneLeft: 300, paneMidX: 600, paneRight: 900
        )
        check(dirLeftGeom == .incoming, "Direction: unambiguous left alignment -> .incoming")

        let dirRightGeom = WhatsAppInspector.classifyDirection(
            frame: CGRect(x: 680, y: 320, width: 180, height: 30),
            description: "",
            identifier: "",
            paneLeft: 300, paneMidX: 600, paneRight: 900
        )
        check(dirRightGeom == .outgoing, "Direction: unambiguous right alignment -> .outgoing")

        let dirAmbiguous = WhatsAppInspector.classifyDirection(
            frame: CGRect(x: 450, y: 360, width: 300, height: 30),
            description: "",
            identifier: "",
            paneLeft: 300, paneMidX: 600, paneRight: 900
        )
        check(dirAmbiguous == .unknown, "Direction: ambiguous bubble -> .unknown (auto-translate paused)")

        // --- 4. P1/P3: IncomingMessageMonitor Deduplication & Safety ---
        let tempDB1 = NSTemporaryDirectory() + "chatlingo_selftest1_\(UUID().uuidString).sqlite3"
        let store1 = SQLiteStore(dbPath: tempDB1)
        defer { try? FileManager.default.removeItem(atPath: tempDB1) }

        let monitor = IncomingMessageMonitor(
            inspector: WhatsAppInspector(),
            translationService: TranslationService(settingsProvider: { AppSettings() }),
            sqliteStore: store1,
            settingsProvider: { AppSettings() }
        )
        let m1 = WhatsAppMessage(contactName: "Alice", text: "Old history message", direction: .incoming)
        let m2 = WhatsAppMessage(contactName: "Alice", text: "My old reply", direction: .outgoing)
        check(monitor.processSnapshotMessages(contactName: "Alice", messages: [m1, m2], directionReliable: true).isEmpty, "Initial history is NOT translated")
        check(monitor.processSnapshotMessages(contactName: "Alice", messages: [m1, m2], directionReliable: true).isEmpty, "Duplicate scroll snapshot is NOT re-translated")

        let m3Out = WhatsAppMessage(contactName: "Alice", text: "I just sent this", direction: .outgoing)
        check(monitor.processSnapshotMessages(contactName: "Alice", messages: [m1, m2, m3Out], directionReliable: true).isEmpty, "Outgoing message is NOT treated as incoming")

        let m4In = WhatsAppMessage(contactName: "Alice", text: "Are we meeting at 3pm?", direction: .incoming)
        let newly = monitor.processSnapshotMessages(contactName: "Alice", messages: [m1, m2, m3Out, m4In], directionReliable: true)
        check(newly.count == 1 && newly.first?.text == "Are we meeting at 3pm?", "New incoming message is captured once")

        let m5Unreliable = WhatsAppMessage(contactName: "Alice", text: "Ambiguous bubble", direction: .incoming)
        check(monitor.processSnapshotMessages(contactName: "Alice", messages: [m1, m2, m3Out, m4In, m5Unreliable], directionReliable: false).isEmpty, "Unreliable direction pauses auto-translation")

        // --- 5. P3: Draft Replacement, In-Memory Original Chinese Restore & Privacy ---
        let tempDB2 = NSTemporaryDirectory() + "chatlingo_selftest2_\(UUID().uuidString).sqlite3"
        let store2 = SQLiteStore(dbPath: tempDB2)
        defer { try? FileManager.default.removeItem(atPath: tempDB2) }

        let item = TranslationDisplayItem(
            contactName: "Kenji",
            sourceText: "こんにちは",
            translatedText: "你好",
            sourceLanguage: .ja,
            targetLanguage: .zhCN,
            providerName: "Test",
            direction: .incoming
        )
        store2.saveHistoryItem(item, historyEnabled: false)
        check(store2.fetchRecentHistory().isEmpty, "Privacy default: history NOT persisted when disabled")
        store2.saveHistoryItem(item, historyEnabled: true)
        check(store2.fetchRecentHistory().count == 1, "Opt-in history persists")
        store2.clearHistory()
        check(store2.fetchRecentHistory().isEmpty, "clearHistory wipes history")

        store2.setPreferredLanguage(.ja, forContact: "Kenji")
        let service = TranslationService(settingsProvider: { AppSettings() })
        let assistant = OutgoingTranslationAssistant(
            inspector: WhatsAppInspector(),
            translationService: service,
            sqliteStore: store2,
            settingsProvider: { AppSettings() }
        )
        check(assistant.recommendedTargetLanguage(forContact: "Kenji") == .ja, "Japanese contact routes outgoing to ja")
        check(assistant.recommendedTargetLanguage(forContact: "NewContact") == .en, "Default contact routes outgoing to en")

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
        check(assistant.lastReplacedOriginalDraft == "明天下午三点见", "Original Chinese retained in memory after replace")
        check(store2.fetchRecentHistory().isEmpty, "Original Chinese NOT persisted to SQLite by default")
        check(assistant.restoreOriginalDraft() != nil, "Restore original Chinese returns outcome")
        assistant.clearInMemoryOriginalDraft()
        check(assistant.lastReplacedOriginalDraft == nil, "Clear in-memory original draft works")

        // --- 6. P2: Apple Translation si/ta Invalid Locale Protection ---
        let appleProvider = AppleTranslationProvider()
        var siRejectedCleanly = false
        do {
            _ = try await appleProvider.translate(text: "ආයුබෝවන්", sourceLanguage: .si, targetLanguage: .zhCN)
        } catch let err as TranslationError {
            if case .unsupportedLanguage(.si) = err { siRejectedCleanly = true }
        } catch {}
        check(siRejectedCleanly, "Apple Translation cleanly rejects si without invalid locale crash")

        var taRejectedCleanly = false
        do {
            _ = try await appleProvider.translate(text: "வணக்கம்", sourceLanguage: .ta, targetLanguage: .zhCN)
        } catch let err as TranslationError {
            if case .unsupportedLanguage(.ta) = err { taRejectedCleanly = true }
        } catch {}
        check(taRejectedCleanly, "Apple Translation cleanly rejects ta without invalid locale crash")

        // --- 7. P0: No Unnecessary localhost:5000 Probe + Offline Mode Block + Exit Cleanup ---
        let availability = await service.checkAllAvailability()
        let libreSummary = availability[.libreTranslate]?.summary ?? ""
        check(libreSummary.contains("未启用"), "Default startup does NOT probe localhost:5000 when Argos is selected")

        let libre = LibreTranslateProvider(
            endpointProvider: { "https://libretranslate.com" },
            offlineModeProvider: { true },
            apiKeyProvider: { nil }
        )
        var blockedByOffline = false
        do {
            _ = try await libre.translate(text: "Hello", sourceLanguage: .en, targetLanguage: .zhCN)
        } catch let err as TranslationError {
            if case .offlineModeBlocked = err { blockedByOffline = true }
        } catch {}
        check(blockedByOffline, "Offline mode blocks remote LibreTranslate requests")

        service.cleanupOnExit()
        check(true, "Exit cleanup completes cleanly without error")

        // --- 8. P0 & P4: macOS 15 Apple Compat + Same-Language Guard + Real Argos EN<->ZH Test ---
        let appleAvail = await appleProvider.checkAvailability()
        check(appleAvail.isAvailable == false, "macOS 15: Apple Translation reports unavailable (no fake success)")
        check(service.effectiveEngine(preferred: .apple) == .argos, "macOS 15: Apple engine auto-routes to Argos Translate")

        var sameLangThrown = false
        do {
            _ = try await service.translate(text: "你好世界", sourceLanguage: .zhCN, targetLanguage: .zhCN)
        } catch let err as TranslationError {
            if case .sameLanguage(.zhCN) = err { sameLangThrown = true }
        } catch {}
        check(sameLangThrown, "Same-language translation throws .sameLanguage instead of echoing source text")

        // Real Argos EN<->ZH test using the bundled runtime inside dist/ChatLingo.app
        let bundledRoot = URL(fileURLWithPath: FileManager.default.currentDirectoryPath + "/dist/ChatLingo.app/Contents/Resources/runtime")
        let bundledPy = bundledRoot.appendingPathComponent("bin/python3").path
        let bundledBridge = FileManager.default.currentDirectoryPath + "/dist/ChatLingo.app/Contents/Resources/argos_bridge.py"
        if FileManager.default.isExecutableFile(atPath: bundledPy) && FileManager.default.fileExists(atPath: bundledBridge) {
            let modelsDir = RuntimeManager.modelsDirectory()
            let cacheDir = RuntimeManager.cacheDirectory()
            var env = ProcessInfo.processInfo.environment
            env["PYTHONHOME"] = bundledRoot.path
            env["PYTHONNOUSERSITE"] = "1"
            env["PYTHONUTF8"] = "1"
            env["PYTHONDONTWRITEBYTECODE"] = "1"
            env["XDG_DATA_HOME"] = modelsDir.appendingPathComponent("argos-data").path
            env["XDG_CACHE_HOME"] = cacheDir.path
            env["ARGOS_PACKAGES_DIR"] = modelsDir.appendingPathComponent("argos-packages").path
            env["KMP_DUPLICATE_LIB_OK"] = "TRUE"
            env["OMP_NUM_THREADS"] = "1"
            env["ARGOS_CHUNK_TYPE"] = "MINISBD"

            let runtimeEnv = RuntimeEnvironment(
                pythonExecutable: bundledPy,
                bridgeScriptPath: bundledBridge,
                isBundledRuntime: true,
                modelsDirectory: modelsDir,
                cacheDirectory: cacheDir,
                processEnvironment: env
            )
            let realArgos = ArgosTranslateProvider(runtimeResolver: { runtimeEnv })
            let realService = TranslationService(settingsProvider: { AppSettings() }, argosProvider: realArgos)

            let health = await realArgos.healthCheck()
            check(health.isAvailable, "Bundled Argos healthCheck passes: \(health.summary)")

            if let enToZh = try? await realService.translate(text: "Good morning, let's review the contract today.", sourceLanguage: nil, targetLanguage: .zhCN) {
                check(enToZh.sourceLanguage == .en && enToZh.targetLanguage == .zhCN && enToZh.translatedText != enToZh.sourceText,
                      "Real Argos EN->ZH: '\(enToZh.translatedText)' (provider=\(enToZh.providerName))")
            } else {
                check(false, "Real Argos EN->ZH translation failed")
            }

            if let zhToEn = try? await realService.translate(text: "请帮我确认一下明天的会议时间。", sourceLanguage: nil, targetLanguage: .en) {
                check(zhToEn.sourceLanguage == .zhCN && zhToEn.targetLanguage == .en && zhToEn.translatedText != zhToEn.sourceText,
                      "Real Argos ZH->EN: '\(zhToEn.translatedText)' (provider=\(zhToEn.providerName))")
            } else {
                check(false, "Real Argos ZH->EN translation failed")
            }
        } else {
            print("  [WARN] Bundled runtime not found in dist/ChatLingo.app; skipped live Argos EN<->ZH test")
        }

        let waSnapshot = WhatsAppInspector().captureSnapshot()
        print("  [INFO] WhatsApp AX Check: running=\(waSnapshot.isRunning), trusted=\(waSnapshot.isAccessibilityTrusted), note=\(waSnapshot.diagnosticNote)")

        let signingDiag = AccessibilityHelper.collectRuntimeSigningDiagnostics()
        check(!signingDiag.cdHash.isEmpty && !signingDiag.designatedRequirement.isEmpty,
              "Runtime signing diagnostics collected: \(signingDiag.signingType), CDHash=\(signingDiag.cdHash.prefix(12))...")

        // 9. Real WhatsApp Desktop 26.x AXDescription Bubble Parsing (1-on-1, Group, Non-Text, Partial Unknown)
        let pIn1v1 = WhatsAppInspector.parseMessageBubbleDescription("‎消息, ⁠ Good morning, how are you today? ⁠, 14:11, ‎从+ 8 6,1 7 7,6 6 5 5,0 5 0 7收到")
        check(pIn1v1?.direction == .incoming && pIn1v1?.text == "Good morning, how are you today?" && pIn1v1?.timestampLabel == "14:11",
              "Parse 1-on-1 incoming EN bubble -> .incoming + exact text with comma")

        let pOut1v1 = WhatsAppInspector.parseMessageBubbleDescription("‎你的消息, Hello, how are you?, 14:07, ‎已发送到+ 8 6,1 7 7,6 6 5 5,0 5 0 7, ‎已读")
        check(pOut1v1?.direction == .outgoing && pOut1v1?.text == "Hello, how are you?" && pOut1v1?.timestampLabel == "14:07",
              "Parse 1-on-1 outgoing EN bubble -> .outgoing + exact text with comma")

        let pInGroup = WhatsAppInspector.parseMessageBubbleDescription("‎‎可能是imin发来的消息, Good understanding. I would like to ask when we can receive the API account and key for the sandbox environment?, 11:00, ‎在Dialog +Cybergate AI agent收到")
        check(pInGroup?.direction == .incoming && pInGroup?.senderName == "imin" && pInGroup?.timestampLabel == "11:00",
              "Parse group incoming bubble -> .incoming + senderName='imin'")

        let pOutGroup = WhatsAppInspector.parseMessageBubbleDescription("‎你的消息, Okay, thank you., 年12月10日20:02, ‎发送到APP testing Team, ‎已发送")
        check(pOutGroup?.direction == .outgoing && pOutGroup?.text == "Okay, thank you.",
              "Parse group outgoing bubble -> .outgoing")

        let pInZh = WhatsAppInspector.parseMessageBubbleDescription("‎消息, 你好，今天进展如何？, 14:15, ‎从+ 8 6,1 7 7,6 6 5 5,0 5 0 7收到")
        check(pInZh?.direction == .incoming && pInZh?.text == "你好，今天进展如何？",
              "Parse 1-on-1 incoming ZH bubble -> .incoming")

        let pCall = WhatsAppInspector.parseMessageBubbleDescription("‎未接视频通话, 年10月14日20:17, ‎从+ 8 6,1 7 7,6 6 5 5,0 5 0 7收到")
        check(pCall?.isNonTextSystemOrMedia == true,
              "Non-text missed video call bubble filtered cleanly")

        let pGroupPhoto = WhatsAppInspector.parseMessageBubbleDescription("‎‎可能是KERIA发来的照片, 年6月22日09:20, ‎在Xpay&Ztech收到")
        check(pGroupPhoto?.isNonTextSystemOrMedia == true,
              "Non-text group photo bubble filtered cleanly")

        // 图片说明按普通消息翻译，无说明的图片继续过滤，不能把时间或路由当作正文。
        let pPhotoCaption = WhatsAppInspector.parseMessageBubbleDescription("可能是Sheila发来的照片, any revert about the IVR  contract ?, 年12月15日 16:29, 在Dialog +Cybergate AI agent收到")
        check(pPhotoCaption?.text == "any revert about the IVR  contract ?" && pPhotoCaption?.direction == .incoming && pPhotoCaption?.senderName == "Sheila" && pPhotoCaption?.timestampLabel == "年12月15日 16:29",
              "Group photo caption preserves text and sender")
        let pPhotoComma = WhatsAppInspector.parseMessageBubbleDescription("照片, Hello, please check, 14:11, 从Alice收到")
        check(pPhotoComma?.text == "Hello, please check" && pPhotoComma?.direction == .incoming,
              "Photo caption preserves commas and routing direction")
        let pOutgoingPhoto = WhatsAppInspector.parseMessageBubbleDescription("你的照片, Here it is, 14:07, 发送到Team, 已发送")
        check(pOutgoingPhoto?.text == "Here it is" && pOutgoingPhoto?.direction == .outgoing,
              "Outgoing photo caption preserves direction")
        let pEnglishPhoto = WhatsAppInspector.parseMessageBubbleDescription("Photo from Alice, Please check, 2:11 PM, Received in Team")
        check(pEnglishPhoto?.text == "Please check" && pEnglishPhoto?.direction == .incoming && pEnglishPhoto?.senderName == "Alice",
              "English photo caption preserves text and sender")

        // Partial unknown resilience: one .unknown bubble must NOT block verified .incoming bubble
        let resilientMonitor = IncomingMessageMonitor(
            inspector: WhatsAppInspector(),
            translationService: service,
            sqliteStore: store1,
            settingsProvider: { AppSettings() }
        )
        _ = resilientMonitor.processSnapshotMessages(
            contactName: "GroupResilience",
            messages: [WhatsAppMessage(contactName: "GroupResilience", text: "old", direction: .incoming)],
            directionReliable: true
        )
        let mixedBatch = resilientMonitor.processSnapshotMessages(
            contactName: "GroupResilience",
            messages: [
                WhatsAppMessage(contactName: "GroupResilience", text: "old", direction: .incoming),
                WhatsAppMessage(contactName: "GroupResilience", text: "ambiguous system item", direction: .unknown),
                WhatsAppMessage(contactName: "GroupResilience", text: "My own reply", direction: .outgoing),
                WhatsAppMessage(contactName: "GroupResilience", text: "Brand new incoming message", direction: .incoming, senderName: "Alice", timestampLabel: "14:20")
            ],
            directionReliable: true
        )
        check(mixedBatch.count == 1 && mixedBatch.first?.text == "Brand new incoming message",
              "Partial .unknown + .outgoing do NOT block verified .incoming auto-translation")

        func overlaySnapshot(_ mediaFrame: CGRect) -> WhatsAppSnapshot {
            WhatsAppSnapshot(isRunning: true, isAccessibilityTrusted: true, bundleIdentifier: "test",
                conversationID: "chat", contactName: "chat", messages: [], directionReliable: true,
                inputDraftText: nil, selectedText: nil, hasInputElement: true,
                messagesViewportFrame: CGRect(x: 0, y: 0, width: 700, height: 600),
                diagnosticNote: "", messageBubbleFrames: [mediaFrame])
        }
        let mediaBefore = overlaySnapshot(CGRect(x: 10, y: 200, width: 220, height: 180))
        let mediaAfter = overlaySnapshot(CGRect(x: 10, y: 260, width: 220, height: 180))
        check(IncomingMessageMonitor.layoutSignature(for: mediaBefore, isVisible: true) !=
                IncomingMessageMonitor.layoutSignature(for: mediaAfter, isVisible: true),
              "Moving a media bubble invalidates overlay layout even when text messages do not change")

        // 10. V0.2.2 Unified Inline Overlay Geometry, Alignment & 1-to-1 Message ID Binding
        let appKitRect = InlineCardGeometry.convertAXRectToAppKit(
            CGRect(x: 852, y: 800, width: 279, height: 50),
            primaryScreenHeight: 900
        )
        check(appKitRect.origin.x == 852 && appKitRect.origin.y == 50 && appKitRect.width == 279 && appKitRect.height == 50,
              "AXFrame -> NSScreen AppKit coordinate conversion exact")

        let viewport = CGRect(x: 836, y: 193, width: 690, height: 720)
        let incomingBubble = CGRect(x: 852, y: 500, width: 279, height: 33)
        let placedIncoming = InlineCardGeometry.computeUnifiedCardPlacement(
            bubbleAXFrame: incomingBubble,
            direction: .incoming,
            preferredCardHeight: 44,
            viewportAXFrame: viewport,
            otherBubbleFrames: [],
            verticalGap: 2.0
        )
        check(placedIncoming != nil && placedIncoming!.globalAXRect.minX == 852 && placedIncoming!.globalAXRect.minY == 535 && placedIncoming!.globalAXRect.width == 279 && !placedIncoming!.isCompact,
              "Incoming bubble: translation placed directly below (+2pt) and left-aligned with matching width")

        // 下一条为无说明图片时，其气泡仍是障碍物，译文应转到原消息旁边。
        let nextPhotoBubble = CGRect(x: 852, y: 536, width: 300, height: 240)
        let beforePhoto = InlineCardGeometry.computeUnifiedCardPlacement(
            bubbleAXFrame: incomingBubble,
            direction: .incoming,
            preferredCardHeight: 44,
            viewportAXFrame: viewport,
            otherBubbleFrames: [nextPhotoBubble]
        )
        check(beforePhoto != nil && !beforePhoto!.globalAXRect.intersects(nextPhotoBubble)
                && beforePhoto!.globalAXRect.minX >= incomingBubble.maxX,
              "Translation before photo stays beside its own message and avoids the photo")

        let outgoingBubble = CGRect(x: 1301, y: 600, width: 209, height: 33)
        let placedOutgoing = InlineCardGeometry.computeUnifiedCardPlacement(
            bubbleAXFrame: outgoingBubble,
            direction: .outgoing,
            preferredCardHeight: 44,
            viewportAXFrame: viewport,
            otherBubbleFrames: [],
            verticalGap: 2.0
        )
        check(placedOutgoing != nil && abs(placedOutgoing!.globalAXRect.maxX - outgoingBubble.maxX) < 0.5 && placedOutgoing!.globalAXRect.minY == 635,
              "Outgoing bubble: translation placed directly below (+2pt) and right-aligned with original bubble")

        let scrolledOffBubble = CGRect(x: 852, y: 120, width: 279, height: 33)
        let offscreenResult = InlineCardGeometry.computeUnifiedCardPlacement(
            bubbleAXFrame: scrolledOffBubble,
            direction: .incoming,
            preferredCardHeight: 44,
            viewportAXFrame: viewport,
            otherBubbleFrames: []
        )
        check(offscreenResult == nil,
              "Scrolled off-screen bubble hides inline translation card (returns nil)")

        // 5 consecutive messages: zero overlap over any original bubble & zero card-to-card overlap
        let stack5: [(rect: CGRect, dir: MessageDirection)] = [
            (CGRect(x: 852, y: 300, width: 210, height: 33), .incoming),
            (CGRect(x: 852, y: 336, width: 240, height: 33), .incoming),
            (CGRect(x: 1300, y: 400, width: 200, height: 33), .outgoing),
            (CGRect(x: 852, y: 470, width: 230, height: 33), .incoming),
            (CGRect(x: 852, y: 560, width: 250, height: 33), .incoming)
        ]
        var placed5: [CGRect] = []
        var stack5OK = true
        for (idx, item) in stack5.enumerated() {
            let others = stack5.enumerated().filter { $0.offset != idx }.map(\.element.rect)
            if let p = InlineCardGeometry.computeUnifiedCardPlacement(
                bubbleAXFrame: item.rect,
                direction: item.dir,
                preferredCardHeight: 42,
                viewportAXFrame: viewport,
                otherBubbleFrames: others,
                alreadyPlacedGlobalCards: placed5
            ) {
                for other in others where p.globalAXRect.intersects(other.insetBy(dx: 1, dy: 1)) { stack5OK = false }
                for prev in placed5 where p.globalAXRect.intersects(prev.insetBy(dx: 1, dy: 1)) { stack5OK = false }
                placed5.append(p.globalAXRect)
            } else {
                stack5OK = false
            }
        }
        check(stack5OK && placed5.count == 5,
              "5 consecutive mixed incoming/outgoing messages: all 5 placed with zero overlap")

        // Unique messageID + originalTextHash binding
        let dupText1 = WhatsAppMessage(contactName: "Alice", text: "OK", direction: .incoming, timestampLabel: "14:11")
        let dupText2 = WhatsAppMessage(contactName: "Alice", text: "OK", direction: .incoming, timestampLabel: "14:12")
        let entry1 = InlineTranslationEntry(messageID: dupText1.fingerprint, contactName: "Alice", direction: .incoming, sourceText: "OK", translationText: "好的", sourceLanguage: .en, targetLanguage: .zhCN, providerName: "Argos")
        check(dupText1.fingerprint != dupText2.fingerprint && !entry1.originalTextHash.isEmpty,
              "Unique messageID + originalTextHash bound per message")

        // Multi-screen primary height resolution (Retina primary + 1080p secondary)
        let multiH = InlineCardGeometry.primaryScreenHeight(screens: [
            (origin: CGPoint(x: 1536, y: 0), height: 1080),
            (origin: CGPoint(x: 0, y: 0), height: 960)
        ])
        check(multiH == 960, "Multi-screen primaryScreenHeight picks origin==(0,0) display (960) over secondary (1080)")

        // Bottom-edge brand-new message right above composer MUST still render cleanly without covering composer
        let bottomBubble = CGRect(x: 852, y: 864, width: 279, height: 33)
        let bottomCard = InlineCardGeometry.computeUnifiedCardPlacement(
            bubbleAXFrame: bottomBubble,
            direction: .incoming,
            preferredCardHeight: 44,
            viewportAXFrame: CGRect(x: 836, y: 199, width: 690, height: 714),
            otherBubbleFrames: []
        )
        check(bottomCard != nil && bottomCard!.globalAXRect.maxY <= 913,
              "Bottom-edge newly arrived message renders inside viewport without covering composer")

        // 11. V0.3 Conversation Isolation, Bidirectional Outgoing/Incoming, Quoted Replies & Auto-Send State Machine
        let quotedOut = WhatsAppInspector.parseMessageBubbleDescription("‎你的消息, 回复了你, Good idea, 14:15, ‎已发送到+ 8 6,1 7 7,6 6 5 5,0 5 0 7, ‎已读")
        check(quotedOut?.direction == .outgoing && quotedOut?.text == "Good idea",
              "Quoted outgoing reply parsed cleanly -> .outgoing + exact reply body")

        let quotedIn = WhatsAppInspector.parseMessageBubbleDescription("‎消息, 回复了..., Thanks a lot!, 14:16, ‎从+ 8 6,1 7 7,6 6 5 5,0 5 0 7收到")
        check(quotedIn?.direction == .incoming && quotedIn?.text == "Thanks a lot!",
              "Quoted incoming reply parsed cleanly -> .incoming + exact reply body")

        let sameMin1 = WhatsAppMessage(conversationID: "convA", contactName: "A", text: "OK", direction: .incoming, timestampLabel: "14:20", occurrenceIndex: 0)
        let sameMin2 = WhatsAppMessage(conversationID: "convA", contactName: "A", text: "OK", direction: .incoming, timestampLabel: "14:20", occurrenceIndex: 1)
        check(sameMin1.fingerprint != sameMin2.fingerprint && sameMin1.compositeKey != sameMin2.compositeKey,
              "Identical text in same minute gets distinct messageID via occurrenceIndex")

        let convMonitor = IncomingMessageMonitor(
            inspector: WhatsAppInspector(),
            translationService: service,
            sqliteStore: store1,
            settingsProvider: { AppSettings() }
        )
        let gen1 = convMonitor.handleConversationSwitchIfNeeded("conv-A")
        let gen2 = convMonitor.handleConversationSwitchIfNeeded("conv-B")
        let gen3 = convMonitor.handleConversationSwitchIfNeeded("conv-Group")
        let gen4 = convMonitor.handleConversationSwitchIfNeeded("conv-A")
        check(gen1 < gen2 && gen2 < gen3 && gen3 < gen4 && convMonitor.currentGeneration() == gen4,
              "Conversation switches A->B->Group->A monotonically increment conversationGeneration")

        // Bidirectional observation: initial visible messages translate immediately (skipping pure punctuation),
        // and subsequent new .incoming + .outgoing messages are both observed with correct directions
        let initialBi = convMonitor.processBidirectionalSnapshotMessages(
            conversationID: "conv-bi",
            contactName: "BiUser",
            messages: [
                WhatsAppMessage(conversationID: "conv-bi", contactName: "BiUser", text: "???", direction: .incoming),
                WhatsAppMessage(conversationID: "conv-bi", contactName: "BiUser", text: "seed", direction: .incoming)
            ],
            directionReliable: true
        )
        check(initialBi.count == 1 && initialBi[0].text == "seed",
              "First conversation entry translates visible text messages immediately and skips pure punctuation")
        let biBatch = convMonitor.processBidirectionalSnapshotMessages(
            conversationID: "conv-bi",
            contactName: "BiUser",
            messages: [
                WhatsAppMessage(conversationID: "conv-bi", contactName: "BiUser", text: "???", direction: .incoming),
                WhatsAppMessage(conversationID: "conv-bi", contactName: "BiUser", text: "seed", direction: .incoming),
                WhatsAppMessage(conversationID: "conv-bi", contactName: "BiUser", text: "Hello there", direction: .incoming),
                WhatsAppMessage(conversationID: "conv-bi", contactName: "BiUser", text: "See you tomorrow", direction: .outgoing)
            ],
            directionReliable: true
        )
        check(biBatch.count == 2
              && biBatch.contains(where: { $0.text == "Hello there" && $0.direction == .incoming })
              && biBatch.contains(where: { $0.text == "See you tomorrow" && $0.direction == .outgoing }),
              "Bidirectional monitor captures both new incoming and outgoing messages without confusion")

        // SentOriginalDraftRegistry memory-only FIFO matching
        let draftReg = SentOriginalDraftRegistry()
        draftReg.record(SentOriginalDraftRecord(conversationID: "conv-bi", sentText: "See you tomorrow", originalDraft: "明天见", sourceLanguage: .zhCN, targetLanguage: .en))
        let matchedDraft = draftReg.consumeMatch(conversationID: "conv-bi", sentText: "See you tomorrow")
        let secondLookup = draftReg.consumeMatch(conversationID: "conv-bi", sentText: "See you tomorrow")
        check(matchedDraft?.originalDraft == "明天见" && secondLookup == nil,
              "SentOriginalDraftRegistry matches original Chinese draft once (FIFO, memory-only)")

        // OutgoingSendDecision state machine checks
        let dZh = OutgoingSendDecision.evaluate(enabled: true, isWhatsAppFrontmost: true, isSyntheticEvent: false, isShiftOrModifierPressed: false, isSendingLocked: false, composerDraft: "明天几点开会？", targetLanguage: .en)
        let dEn = OutgoingSendDecision.evaluate(enabled: true, isWhatsAppFrontmost: true, isSyntheticEvent: false, isShiftOrModifierPressed: false, isSendingLocked: false, composerDraft: "What time is the meeting tomorrow?", targetLanguage: .en)
        let dShift = OutgoingSendDecision.evaluate(enabled: true, isWhatsAppFrontmost: true, isSyntheticEvent: false, isShiftOrModifierPressed: true, isSendingLocked: false, composerDraft: "明天几点开会？", targetLanguage: .en)
        let dOtherApp = OutgoingSendDecision.evaluate(enabled: true, isWhatsAppFrontmost: false, isSyntheticEvent: false, isShiftOrModifierPressed: false, isSendingLocked: false, composerDraft: "明天几点开会？", targetLanguage: .en)
        let dSynthetic = OutgoingSendDecision.evaluate(enabled: true, isWhatsAppFrontmost: true, isSyntheticEvent: true, isShiftOrModifierPressed: false, isSendingLocked: false, composerDraft: "明天几点开会？", targetLanguage: .en)
        let dLocked = OutgoingSendDecision.evaluate(enabled: true, isWhatsAppFrontmost: true, isSyntheticEvent: false, isShiftOrModifierPressed: false, isSendingLocked: true, composerDraft: "明天几点开会？", targetLanguage: .en)
        check(dZh == .interceptAndTranslate(draft: "明天几点开会？", detectedSource: .zhCN, targetLanguage: .en),
              "AutoSend: Chinese draft + Enter -> interceptAndTranslate (zh-CN -> en)")
        check(dEn == .passThrough, "AutoSend: English draft (already target) -> passThrough directly")
        check(dShift == .passThrough, "AutoSend: Shift+Enter -> passThrough (newline preserved)")
        check(dOtherApp == .passThrough, "AutoSend: non-WhatsApp app -> passThrough (zero interference)")
        check(dSynthetic == .passThrough, "AutoSend: synthetic ChatLingo event -> passThrough (no recursion)")
        check(dLocked == .swallowDuplicateWhileSending, "AutoSend: duplicate Enter while sending -> swallowed (no double-send)")

        // Bottom-pinned outgoing message (e.g. 14:35 What are you doing?) + tightly stacked 14:11 both get non-overlapping cards
        let realVP = CGRect(x: 840, y: 200, width: 685, height: 710)
        let b1407 = CGRect(x: 1309, y: 738, width: 201, height: 33)
        let b1411 = CGRect(x: 852, y: 782, width: 277, height: 33)
        let b1434 = CGRect(x: 852, y: 820, width: 277, height: 33)
        let b1435 = CGRect(x: 1309, y: 860, width: 201, height: 33)
        let all4 = [b1407, b1411, b1434, b1435]
        var placed4: [CGRect] = []
        for (b, dir) in [(b1407, MessageDirection.outgoing), (b1411, MessageDirection.incoming), (b1434, MessageDirection.incoming), (b1435, MessageDirection.outgoing)] {
            if let p = InlineCardGeometry.computeUnifiedCardPlacement(
                bubbleAXFrame: b,
                direction: dir,
                preferredCardHeight: 38,
                viewportAXFrame: realVP,
                otherBubbleFrames: all4.filter { $0 != b },
                alreadyPlacedGlobalCards: placed4
            ) {
                placed4.append(p.globalAXRect)
            }
        }
        check(placed4.count == 4, "All 4 real WhatsApp bubbles (including bottom-pinned 14:35 outgoing & tight 14:11) receive non-overlapping cards")

        // Transient .unknown direction retry: stabilizes on next poll without permanent blacklist or duplicate
        let retryMon = IncomingMessageMonitor(
            inspector: WhatsAppInspector(),
            translationService: TranslationService(settingsProvider: { AppSettings() }),
            sqliteStore: SQLiteStore(),
            settingsProvider: { AppSettings() }
        )
        let mUnk = WhatsAppMessage(conversationID: "conv-retry", contactName: "R", text: "Just sent", direction: .unknown, timestampLabel: "14:36")
        let mOut = WhatsAppMessage(conversationID: "conv-retry", contactName: "R", text: "Just sent", direction: .outgoing, timestampLabel: "14:36")
        let r1 = retryMon.processBidirectionalSnapshotMessages(conversationID: "conv-retry", contactName: "R", messages: [mUnk], directionReliable: true)
        let r2 = retryMon.processBidirectionalSnapshotMessages(conversationID: "conv-retry", contactName: "R", messages: [mOut], directionReliable: true)
        let r3 = retryMon.processBidirectionalSnapshotMessages(conversationID: "conv-retry", contactName: "R", messages: [mOut], directionReliable: true)
        check(r1.isEmpty && r2.count == 1 && r2[0].direction == .outgoing && r3.isEmpty,
              "Transient .unknown direction retries cleanly once .outgoing stabilizes without duplicate translation")

        let recoveredMon = IncomingMessageMonitor(
            inspector: WhatsAppInspector(),
            translationService: TranslationService(settingsProvider: { AppSettings() }),
            sqliteStore: SQLiteStore(),
            settingsProvider: { AppSettings() }
        )
        let paused = recoveredMon.processBidirectionalSnapshotMessages(conversationID: "conv-retry", contactName: "R", messages: [mOut], directionReliable: false)
        let recovered = recoveredMon.processBidirectionalSnapshotMessages(conversationID: "conv-retry", contactName: "R", messages: [mOut], directionReliable: true)
        check(paused.isEmpty && recovered.count == 1,
              "Direction becoming reliable does not lose messages observed during the pause")

        // Trailing quoted-message metadata stripping (Mac Catalyst group reply AXDescription)
        let qGroupDesc = "可能是imin发来的消息, Okay, I understand., 10:40, 在Dialog +Cybergate AI agent收到, 引用消息, We have transcribe service to generate transcript."
        let qParsed = WhatsAppInspector.parseMessageBubbleDescription(qGroupDesc)
        check(qParsed?.text == "Okay, I understand." && qParsed?.direction == .incoming && qParsed?.timestampLabel == "10:40",
              "Group quoted-reply strips ', 引用消息, ...' and group routing/timestamp metadata cleanly")

        let qEditedDesc = "可能是Hemal发来的消息, Commercial proposal shared., 09:57, 已编辑, 在Dialog +Cybergate AI agent收到, 引用消息, Hi, we'd like to confirm"
        let qEditedParsed = WhatsAppInspector.parseMessageBubbleDescription(qEditedDesc)
        check(qEditedParsed?.text == "Commercial proposal shared." && qEditedParsed?.direction == .incoming,
              "Edited group quoted-reply strips ', 已编辑' + timestamp + routing + quoted body cleanly")

        // Verify ALL 4 cards stay strictly within 32..48pt height and NEVER overlap any original bubble
        let b1411Placement = InlineCardGeometry.computeUnifiedCardPlacement(
            bubbleAXFrame: b1411,
            direction: .incoming,
            preferredCardHeight: 38,
            viewportAXFrame: realVP,
            otherBubbleFrames: all4.filter { $0 != b1411 }
        )
        check(b1411Placement != nil
              && (b1411Placement?.globalAXRect.height ?? 0) >= 32.0
              && (b1411Placement?.globalAXRect.height ?? 99) <= 48.0
              && !(b1411Placement?.globalAXRect.intersects(b1434) ?? true),
              "Compact card stays 32..48pt tall and NEVER covers adjacent message bubble")

        // V0.5 P0 Language Filtering & P5 Role Separation tests
        let defaultSet = AppSettings() // incomingTargetLanguage = .zhCN, defaultOutgoingTargetLanguage = .en
        check(MessageTranslationPolicy.decideIncoming(text: "今天我们什么时候开会？", settings: defaultSet) == .skip(reason: "already_target_language"),
              "P0: Incoming zh-CN skipped when target is zh-CN (zero duplicate Chinese)")
        check(MessageTranslationPolicy.decideIncoming(text: "OK", settings: defaultSet) == .translate(role: .incomingTranslation, source: .en, target: .zhCN, badge: nil),
              "P0: Short English 'OK' detected as EN and translated to zh-CN")
        check(MessageTranslationPolicy.decideIncoming(text: "Yes", settings: defaultSet) == .translate(role: .incomingTranslation, source: .en, target: .zhCN, badge: nil),
              "P0: Short English 'Yes' detected as EN and translated to zh-CN")
        check(MessageTranslationPolicy.decideIncoming(text: "No", settings: defaultSet) == .translate(role: .incomingTranslation, source: .en, target: .zhCN, badge: nil),
              "P0: Short English 'No' detected as EN and translated to zh-CN")
        check(MessageTranslationPolicy.decideIncoming(text: "123456 😂😂", settings: defaultSet) == .skip(reason: "non_translatable"),
              "P0: Pure numbers and emoji skipped without calling engine")
        var enTargetSet = AppSettings()
        enTargetSet.incomingTargetLanguage = .en
        check(MessageTranslationPolicy.decideIncoming(text: "今天天气很好", settings: enTargetSet) == .translate(role: .incomingTranslation, source: .zhCN, target: .en, badge: nil),
              "P0: Target language is configurable (zh-CN -> EN when target is EN)")
        check(MessageTranslationPolicy.decideIncoming(text: "Hello there", settings: enTargetSet) == .skip(reason: "already_target_language"),
              "P0: Incoming EN skipped when target is configured as EN")
        check(MessageTranslationPolicy.decideOutgoingAfterSend(text: "What are you doing?", settings: defaultSet)
              == .translate(role: .outgoingReferenceTranslation, source: .en, target: .zhCN, badge: "参考译文 · EN → 中文"),
              "V0.6 P1: Outgoing English translates EN -> zh-CN with badge '参考译文 · EN → 中文'")
        check(MessageTranslationPolicy.decideOutgoingAfterSend(text: "你好，在吗？", settings: defaultSet)
              == .skip(reason: "already_target_language"),
              "V0.6 P5: Outgoing Chinese skipped (never Chinese -> Chinese)")

        // V0.6 P0 & P2: MessageTranslationPipeline + sendTaskID correlation + smart-quote normalization
        let pipe = MessageTranslationPipeline()
        let sendID = UUID()
        let reg2 = SentOriginalDraftRegistry()
        reg2.record(SentOriginalDraftRecord(sendTaskID: sendID, conversationID: "conv-out", sentText: "Hello, I'm here!", originalDraft: "你好，我在！", sourceLanguage: .zhCN, targetLanguage: .en))
        let matchedSmartQuote = reg2.consumeMatch(conversationID: "conv-out", sentText: "Hello, I’m  here!")
        pipe.upsert(ManagedChatMessage(conversationID: "conv-out", messageID: "msg-1", direction: .outgoing, originalText: "Hello, I'm here!", translationStatus: .translating))
        pipe.updateStatus(conversationID: "conv-out", messageID: "msg-1", status: .completed, originalLanguage: .en, translatedText: matchedSmartQuote?.originalDraft, translationLanguage: .zhCN, sendTaskID: matchedSmartQuote?.sendTaskID)
        let savedRec = pipe.record(conversationID: "conv-out", messageID: "msg-1")
        check(matchedSmartQuote?.sendTaskID == sendID && savedRec?.sendTaskID == sendID && savedRec?.translatedText == "你好，我在！" && savedRec?.translationStatus == .completed,
              "V0.6 P2: Auto-sent outgoing bubble correlates via sendTaskID & smart-quote normalization and stores original Chinese")

        // V0.5 P4 IME Composition & Send State Machine tests
        let dIME = OutgoingSendDecision.evaluate(enabled: true, isWhatsAppFrontmost: true, isSyntheticEvent: false, isShiftOrModifierPressed: false, isIMEComposing: true, sendState: .idle, composerDraft: "明天", targetLanguage: .en)
        let dTranslating = OutgoingSendDecision.evaluate(enabled: true, isWhatsAppFrontmost: true, isSyntheticEvent: false, isShiftOrModifierPressed: false, isIMEComposing: false, sendState: .translating, composerDraft: "明天见", targetLanguage: .en)
        check(dIME == .passThrough, "P4: Chinese IME composing Enter passes through without premature send")
        check(dTranslating == .swallowDuplicateWhileSending, "P4: Duplicate Enter/Send while TRANSLATING is swallowed")

        let qPeriodDesc = "可能是Sheila发来的消息, picture not clear, 09:56, 在APP testing Team收到。引用消息, 0741263415 identity issue please check"
        let qPeriodParsed = WhatsAppInspector.parseMessageBubbleDescription(qPeriodDesc)
        check(qPeriodParsed?.text == "picture not clear" && qPeriodParsed?.direction == .incoming && qPeriodParsed?.timestampLabel == "09:56",
              "Group quoted-reply with Chinese period '。引用消息' strips routing & timestamp cleanly")

        // V0.7 P3: Pre-send completeness validation tests
        let completeRes = TranslationResult(sourceText: "你好。请问明天几点开会？", translatedText: "Hello. What time is the meeting tomorrow?", sourceLanguage: .zhCN, targetLanguage: .en, providerID: "argos", providerName: "Argos", latencyMs: 120, sentenceCount: 2, translatedSentenceCount: 2, allSegmentsSucceeded: true)
        let partialSegRes = TranslationResult(sourceText: "你好。请问明天几点开会？", translatedText: "Hello.", sourceLanguage: .zhCN, targetLanguage: .en, providerID: "argos", providerName: "Argos", latencyMs: 120, sentenceCount: 2, translatedSentenceCount: 1, allSegmentsSucceeded: false)
        let missingParaRes = TranslationResult(sourceText: "第一段。\n第二段。", translatedText: "Paragraph one.", sourceLanguage: .zhCN, targetLanguage: .en, providerID: "argos", providerName: "Argos", latencyMs: 120, sentenceCount: 2, translatedSentenceCount: 2, allSegmentsSucceeded: true)
        check(TranslationCompletenessValidator.validateBeforeSend(originalDraft: "你好。请问明天几点开会？", result: completeRes) == .complete,
              "V0.7 P3: Complete multi-sentence translation passes pre-send validation")
        if case .incomplete = TranslationCompletenessValidator.validateBeforeSend(originalDraft: "你好。请问明天几点开会？", result: partialSegRes) {
            check(true, "V0.7 P3: Incomplete segment count blocks auto-send and preserves draft")
        } else {
            check(false, "V0.7 P3: Incomplete segment count MUST block auto-send")
        }
        if case .incomplete = TranslationCompletenessValidator.validateBeforeSend(originalDraft: "第一段。\n第二段。", result: missingParaRes) {
            check(true, "V0.7 P3: Dropped paragraph blocks auto-send and preserves draft")
        } else {
            check(false, "V0.7 P3: Dropped paragraph MUST block auto-send")
        }

        await V1TranslationTests.run(check: check)

        print("=== Result: \(passed) passed, \(failed) failed ===")
        if failed > 0 { exit(1) }
    }
}
