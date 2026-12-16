import SwiftUI
import AppKit
import ChatLingoCore

final class ChatLingoAppDelegate: NSObject, NSApplicationDelegate {
    var onDidFinishLaunching: (() -> Void)?

    func applicationDidFinishLaunching(_ notification: Notification) {
        onDidFinishLaunching?()
    }
}

@MainActor
private enum ChatLingoAppRuntime {
    /// Strict process-wide single AppViewModel instance so SwiftUI MenuBarExtra scene updates
    /// can NEVER instantiate a second IncomingMessageMonitor, TranslationCache, or OverlayManager.
    static let sharedViewModel = AppViewModel()
}

@main
struct ChatLingoApp: App {
    @NSApplicationDelegateAdaptor(ChatLingoAppDelegate.self) private var appDelegate
    @ObservedObject private var viewModel = ChatLingoAppRuntime.sharedViewModel

    private static let menuBarTemplateImage: NSImage? = {
        if let url = Bundle.main.url(forResource: "MenuBarIconTemplate", withExtension: "png"),
           let img = NSImage(contentsOf: url) {
            img.size = NSSize(width: 18, height: 18)
            img.isTemplate = true
            return img
        }
        return nil
    }()

    var body: some Scene {
        MenuBarExtra {
            MenuBarContentView(viewModel: viewModel)
                .onAppear {
                    viewModel.start()
                }
        } label: {
            if let icon = Self.menuBarTemplateImage {
                Image(nsImage: icon)
            } else {
                Image(systemName: "globe.asia.australia.fill")
            }
        }
        .menuBarExtraStyle(.window)
    }

    init() {
        let args = CommandLine.arguments
        if let idx = args.firstIndex(of: "--dump-whatsapp-ax"), idx + 1 < args.count {
            let outputPath = args[idx + 1]
            let dump = WhatsAppInspector().dumpWhatsAppAXTree()
            try? dump.write(toFile: outputPath, atomically: true, encoding: .utf8)
            exit(0)
        }
        if let idx = args.firstIndex(of: "--inspect-whatsapp-snapshot"), idx + 1 < args.count {
            let outputPath = args[idx + 1]
            let snap = WhatsAppInspector().captureSnapshot()
            var lines: [String] = []
            lines.append("=== ChatLingo Live WhatsApp Snapshot Verification ===")
            lines.append("isRunning=\(snap.isRunning), isAccessibilityTrusted=\(snap.isAccessibilityTrusted)")
            lines.append("contactName=\(snap.contactName ?? "nil")")
            lines.append("directionReliable=\(snap.directionReliable), hasInputElement=\(snap.hasInputElement)")
            lines.append(String(format: "windowFrame=(%.0f,%.0f,%.0f,%.0f), messagesViewportFrame=(%.0f,%.0f,%.0f,%.0f)",
                                snap.windowFrame.origin.x, snap.windowFrame.origin.y, snap.windowFrame.width, snap.windowFrame.height,
                                snap.messagesViewportFrame.origin.x, snap.messagesViewportFrame.origin.y, snap.messagesViewportFrame.width, snap.messagesViewportFrame.height))
            lines.append("diagnosticNote=\(snap.diagnosticNote)")
            lines.append("messages.count=\(snap.messages.count)")
            for (i, msg) in snap.messages.enumerated() {
                lines.append(String(format: "  [%d] id=%@ | dir=%@ | sender=%@ | ts=%@ | axFrame=(%.0f,%.0f,%.0f,%.0f) | text=\"%@\"",
                                    i, String(msg.fingerprint.prefix(10)), msg.direction.rawValue, msg.senderName ?? "-", msg.timestampLabel ?? "-",
                                    msg.axFrame.origin.x, msg.axFrame.origin.y, msg.axFrame.width, msg.axFrame.height, msg.text))
            }
            try? lines.joined(separator: "\n").write(toFile: outputPath, atomically: true, encoding: .utf8)
            exit(0)
        }

        // Start monitoring automatically on launch on the SINGLE shared AppViewModel instance
        let shouldTranslateVisible = args.contains("--translate-visible-now")
        appDelegate.onDidFinishLaunching = {
            Task { @MainActor in
                let vm = ChatLingoAppRuntime.sharedViewModel
                vm.start()
                if shouldTranslateVisible {
                    try? await Task.sleep(nanoseconds: 900_000_000)
                    await vm.translateVisibleMessagesNow()
                }
            }
        }
    }
}
