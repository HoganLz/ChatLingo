import Foundation
import AppKit
import ApplicationServices
#if canImport(ChatLingoCore)
import ChatLingoCore
#endif

/// Standalone CLI probe to verify real macOS Accessibility capabilities on WhatsApp Desktop.
/// Security: Never logs full chat text; all text values are redacted to length + 2-char prefix.
final class ProbeRunner {
    private var observerEventCount = 0
    private var observerNotifications: [String: Int] = [:]

    func run() {
        print("==================================================")
        print("ChatLingo AccessibilityProbe (Phase 1 Verification)")
        print("==================================================")

        // 1. Check installed bundle ID
        let installedBID = AccessibilityHelper.discoverInstalledWhatsAppBundleID()
        print("[1] Installed WhatsApp Bundle ID: \(installedBID ?? "NOT FOUND")")

        // 2. Check running WhatsApp
        guard let wa = AccessibilityHelper.findRunningWhatsApp() else {
            print("[2] Running WhatsApp: NOT RUNNING")
            print("    Please launch WhatsApp Desktop and re-run AccessibilityProbe.")
            return
        }
        print("[2] Running WhatsApp: YES")
        print("    Bundle ID : \(wa.bundleIdentifier)")
        print("    Name      : \(wa.localizedName)")
        print("    PID       : \(wa.processIdentifier)")
        print("    Active    : \(wa.isActive)")

        // 3. Check Accessibility permission
        let trusted = AccessibilityHelper.isAccessibilityTrusted(prompt: false)
        print("[3] Accessibility Trusted (AXIsProcessTrusted): \(trusted)")
        if !trusted {
            print("    NOTE: Accessibility permission is NOT granted to the current terminal/process.")
            print("    Triggering permission check (non-blocking)...")
            _ = AccessibilityHelper.isAccessibilityTrusted(prompt: true)
        }

        // 4. Fetch main window
        let (appElement, mainWindow) = AccessibilityHelper.mainWindow(for: wa.processIdentifier)
        guard let window = mainWindow else {
            print("[4] Main Window: UNAVAILABLE (either permission denied or window minimized/closed)")
            // Also check AXError directly
            var winRef: CFTypeRef?
            let err = AXUIElementCopyAttributeValue(appElement, kAXWindowsAttribute as CFString, &winRef)
            print("    kAXWindowsAttribute AXError code: \(err.rawValue)")
            return
        }

        let winTitle = AccessibilityHelper.copyStringAttribute(window, attribute: kAXTitleAttribute) ?? "(none)"
        let winFrame = AccessibilityHelper.copyFrame(window)
        print("[4] Main Window: FOUND")
        print("    Title (redacted): \(AccessibilityHelper.redactForLog(winTitle))")
        if let f = winFrame {
            print("    Frame: x=\(Int(f.origin.x)), y=\(Int(f.origin.y)), w=\(Int(f.size.width)), h=\(Int(f.size.height))")
        }

        // 5. Traverse AX tree
        let nodes = AccessibilityHelper.traverseTree(root: window, maxDepth: 16, maxNodes: 800)
        print("[5] AX Tree Traversal: captured \(nodes.count) nodes")

        var roleCounts: [String: Int] = [:]
        var identifierSamples: [String] = []
        var textInputs: [AXNodeSummary] = []
        var listCandidates: [AXNodeSummary] = []
        var staticTexts: [AXNodeSummary] = []

        for node in nodes {
            roleCounts[node.role, default: 0] += 1
            if !node.identifier.isEmpty && !identifierSamples.contains(node.identifier) && identifierSamples.count < 40 {
                identifierSamples.append(node.identifier)
            }
            if node.role == "AXTextArea" || node.role == "AXTextField" {
                textInputs.append(node)
            }
            if node.role == "AXList" || node.role == "AXTable" || node.role == "AXOutline" || node.role == "AXScrollArea" {
                listCandidates.append(node)
            }
            if node.role == "AXStaticText" && (node.valueLength > 0 || !node.title.isEmpty || !node.description.isEmpty) {
                staticTexts.append(node)
            }
        }

        print("    Role distribution:")
        for (role, count) in roleCounts.sorted(by: { $0.value > $1.value }) {
            print("      - \(role.isEmpty ? "(empty)" : role): \(count)")
        }

        print("    Unique AXIdentifier samples (\(identifierSamples.count)):")
        for id in identifierSamples.prefix(25) {
            print("      - \(id)")
        }

        print("    Text inputs found: \(textInputs.count)")
        for input in textInputs.prefix(10) {
            let frameStr = input.frame.map { "(\(Int($0.origin.x)),\(Int($0.origin.y)),\(Int($0.width))x\(Int($0.height)))" } ?? "nil"
            print("      - role=\(input.role) subrole=\(input.subrole) id=\(input.identifier) desc=\(input.description) val=\(input.valueSummary) frame=\(frameStr)")
        }

        print("    List/Table/ScrollArea candidates: \(listCandidates.count)")
        for list in listCandidates.prefix(10) {
            let frameStr = list.frame.map { "(\(Int($0.origin.x)),\(Int($0.origin.y)),\(Int($0.width))x\(Int($0.height)))" } ?? "nil"
            print("      - depth=\(list.depth) role=\(list.role) id=\(list.identifier) desc=\(list.description) kids=\(list.childCount) frame=\(frameStr)")
        }

        print("    StaticText nodes with text: \(staticTexts.count)")
        for st in staticTexts.prefix(20) {
            let frameStr = st.frame.map { "(\(Int($0.origin.x)),\(Int($0.origin.y)),\(Int($0.width))x\(Int($0.height)))" } ?? "nil"
            print("      - depth=\(st.depth) id=\(st.identifier) title=\(st.title) desc=\(st.description) val=\(st.valueSummary) frame=\(frameStr)")
        }

        // 6. Test AXObserver registration
        print("[6] Testing AXObserver registration...")
        var observer: AXObserver?
        let callback: AXObserverCallback = { _, _, notification, refcon in
            guard let refcon = refcon else { return }
            let runner = Unmanaged<ProbeRunner>.fromOpaque(refcon).takeUnretainedValue()
            let name = notification as String
            runner.observerEventCount += 1
            runner.observerNotifications[name, default: 0] += 1
        }
        let createErr = AXObserverCreate(wa.processIdentifier, callback, &observer)
        if createErr == .success, let obs = observer {
            let notifications = [
                kAXValueChangedNotification,
                kAXUIElementDestroyedNotification,
                kAXCreatedNotification,
                kAXFocusedUIElementChangedNotification,
                kAXTitleChangedNotification,
                kAXLayoutChangedNotification
            ]
            let refcon = Unmanaged.passUnretained(self).toOpaque()
            for notif in notifications {
                let addErr = AXObserverAddNotification(obs, appElement, notif as CFString, refcon)
                print("    Register \(notif): AXError=\(addErr.rawValue)")
            }
            CFRunLoopAddSource(CFRunLoopGetCurrent(), AXObserverGetRunLoopSource(obs), .defaultMode)
            print("    Listening for 2 seconds...")
            CFRunLoopRunInMode(.defaultMode, 2.0, false)
            CFRunLoopRemoveSource(CFRunLoopGetCurrent(), AXObserverGetRunLoopSource(obs), .defaultMode)
            print("    AXObserver events received in 2s: \(observerEventCount) (\(observerNotifications))")
        } else {
            print("    AXObserverCreate FAILED: AXError=\(createErr.rawValue)")
        }

        // 7. Controlled polling timing check
        let start = CFAbsoluteTimeGetCurrent()
        let polled = AccessibilityHelper.traverseTree(root: window, maxDepth: 16, maxNodes: 800)
        let elapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1000.0
        print("[7] Controlled poll latency: \(String(format: "%.1f", elapsedMs)) ms for \(polled.count) nodes")
    }
}

ProbeRunner().run()
